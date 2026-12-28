class StripeService
  class StripeError < StandardError; end

  def initialize(account = nil)
    @account = account
  end

  # Create or retrieve a Stripe customer for an account
  def create_or_retrieve_customer
    return nil unless @account

    if @account.stripe_customer_id.present?
      begin
        Stripe::Customer.retrieve(@account.stripe_customer_id)
      rescue Stripe::InvalidRequestError
        # Customer doesn't exist, create new one
        create_customer
      end
    else
      create_customer
    end
  end

  # Create a subscription for an account
  def create_subscription(plan:, payment_method_id:)
    raise StripeError, 'Account is required' unless @account
    raise StripeError, 'Plan is required' unless plan
    raise StripeError, 'Plan must have a Stripe price ID' unless plan.stripe_price_id.present?

    # Commit the customer link before attempting payment.
    if @account.stripe_customer_id.blank?
      new_customer = @account.with_lock do
        create_or_retrieve_customer if @account.stripe_customer_id.blank? && !@account.billable_subscriptions.exists?
      end
    end

    result = @account.with_lock do
      next if @account.billable_subscriptions.exists?

      customer_id = @account.stripe_customer_id
      pending = reconcile_checkout(new_customer: new_customer.present?)
      next if @account.billable_subscriptions.exists?

      attach_payment_method(customer_id, payment_method_id)
      pending ? resume_subscription(pending, plan) : start_subscription(customer_id, plan)
    end
    # Keep the status recovered from Stripe even when checkout is rejected.
    result || raise(StripeError, 'You already have a subscription. Check your plan before continuing.')
  rescue Stripe::StripeError => e
    raise StripeError, e.message
  end

  def reconcile_checkout(new_customer:)
    pending = @account.subscriptions.where(status: 'incomplete').order(created_at: :desc).first
    if pending
      remote = Stripe::Subscription.retrieve(
        id: pending.stripe_subscription_id, expand: ['latest_invoice.confirmation_secret']
      )
      return [pending, remote] if remote.status == 'incomplete'

      pending.sync_from_stripe(remote)
      return if @account.billable_subscriptions.exists?
    end

    recover_subscription unless new_customer
  end

  # A previous Stripe request may have succeeded without a local record.
  def recover_subscription
    subscriptions = Stripe::Subscription.list(
      customer: @account.stripe_customer_id, status: 'all', limit: 100, expand: ['data.latest_invoice.confirmation_secret']
    )
    subscriptions.auto_paging_each do |remote|
      next if %w[canceled incomplete_expired].include?(remote.status)

      items = remote.items.data
      plan = Plan.find_by(stripe_price_id: items.first.price.id) if items.one?
      unless plan && remote.metadata['checkout_account_id'] == @account.id.to_s
        raise StripeError, 'Please contact support to check your existing subscription.'
      end

      subscription = save_subscription(remote, plan)
      return [subscription, remote] if remote.status == 'incomplete'
      return
    end
    nil
  end

  def resume_subscription(pending, plan)
    subscription, remote = pending
    old_price = subscription.stripe_price_id
    if subscription.plan_id != plan.id || (old_price.present? && old_price != plan.stripe_price_id)
      cancel_subscription(subscription, immediately: true)
      return start_subscription(@account.stripe_customer_id, plan)
    end

    secret = remote.latest_invoice&.confirmation_secret&.client_secret
    raise StripeError, 'Payment is still processing. Please try again later.' unless secret

    { subscription: subscription, client_secret: secret }
  end

  def start_subscription(customer_id, plan)
    # A new payment method on a retry must not create a new subscription.
    last_id = @account.subscriptions.maximum(:id) || 0
    remote = Stripe::Subscription.create({
      customer: customer_id,
      items: [{ price: plan.stripe_price_id }],
      metadata: { checkout_account_id: @account.id },
      payment_behavior: 'default_incomplete',
      payment_settings: { save_default_payment_method: 'on_subscription' },
      expand: ['latest_invoice.confirmation_secret', 'items.data']
    }, { idempotency_key: "checkout-#{customer_id}-#{last_id}" })

    {
      subscription: save_subscription(remote, plan),
      client_secret: remote.latest_invoice&.confirmation_secret&.client_secret
    }
  end

  def save_subscription(remote, plan)
    @account.subscriptions.create!(
      Subscription.stripe_attributes(remote).merge(
        plan: plan,
        stripe_subscription_id: remote.id,
        stripe_price_id: plan.stripe_price_id
      )
    )
  end

  # Cancel a subscription
  def cancel_subscription(subscription, immediately: false)
    raise StripeError, 'Subscription is required' unless subscription
    raise StripeError, 'Subscription must have a Stripe subscription ID' unless subscription.stripe_subscription_id.present?

    if immediately
      stripe_subscription = Stripe::Subscription.cancel(subscription.stripe_subscription_id)
      subscription.cancel_immediately!
    else
      stripe_subscription = Stripe::Subscription.update(
        subscription.stripe_subscription_id,
        cancel_at_period_end: true
      )
      subscription.cancel_at_period_end!
    end

    stripe_subscription
  rescue Stripe::StripeError => e
    Rails.logger.error "[StripeService] Error canceling subscription: #{e.message}"
    raise StripeError, e.message
  end

  def change_plan(plan)
    @account.with_lock do
      subscription = @account.billable_subscriptions.sole
      unless subscription.active? || subscription.trialing?
        raise StripeError, 'Please resolve your outstanding bill before changing plans.'
      end
      raise StripeError, 'You are already subscribed to this plan.' if subscription.plan_id == plan.id

      update_subscription(subscription, plan)
    end
  rescue ActiveRecord::RecordNotFound, ActiveRecord::SoleRecordExceeded
    raise StripeError, 'Could not identify a single subscription to change. Please contact support.'
  end

  def update_subscription(subscription, new_plan)
    raise StripeError, 'Subscription is required' unless subscription
    raise StripeError, 'New plan is required' unless new_plan
    raise StripeError, 'Subscription must have a Stripe subscription ID' unless subscription.stripe_subscription_id.present?
    raise StripeError, 'New plan must have a Stripe price ID' unless new_plan.stripe_price_id.present?

    stripe_subscription = Stripe::Subscription.retrieve(subscription.stripe_subscription_id)
    item = stripe_subscription.items.data.sole

    stripe_subscription = Stripe::Subscription.update(
      subscription.stripe_subscription_id,
      items: [{
        id: item.id,
        price: new_plan.stripe_price_id,
        quantity: item.quantity
      }],
      payment_behavior: 'error_if_incomplete',
      proration_behavior: 'create_prorations'
    )

    subscription.update!(Subscription.stripe_attributes(stripe_subscription).merge(
      plan: new_plan,
      stripe_price_id: new_plan.stripe_price_id
    ))

    stripe_subscription
  rescue Enumerable::SoleItemExpectedError
    raise StripeError, 'Please contact support to change this subscription.'
  rescue Stripe::StripeError => e
    Rails.logger.error "[StripeService] Error updating subscription: #{e.message}"
    raise StripeError, e.message
  end

  # Retrieve payment method details
  def retrieve_payment_method
    return nil unless @account&.stripe_customer_id

    customer = Stripe::Customer.retrieve(
      @account.stripe_customer_id,
      { expand: ['invoice_settings.default_payment_method'] }
    )

    customer.invoice_settings&.default_payment_method
  rescue Stripe::StripeError => e
    Rails.logger.error "[StripeService] Error retrieving payment method: #{e.message}"
    nil
  end

  # Update account payment method
  def update_payment_method(payment_method_id)
    raise StripeError, 'Account is required' unless @account

    attach_payment_method(create_or_retrieve_customer.id, payment_method_id)
  rescue Stripe::StripeError => e
    raise StripeError, e.message
  end

  def attach_payment_method(customer_id, payment_method_id)
    payment_method = Stripe::PaymentMethod.attach(
      payment_method_id,
      { customer: customer_id }
    )

    Stripe::Customer.update(
      customer_id,
      invoice_settings: { default_payment_method: payment_method.id }
    )

    update_account_payment_method(payment_method)

    payment_method
  rescue Stripe::StripeError => e
    Rails.logger.error "[StripeService] Error updating payment method: #{e.message}"
    raise StripeError, e.message
  end

  private

  def create_customer
    customer = Stripe::Customer.create(
      email: @account.email,
      name: @account.name,
      metadata: { account_id: @account.id }
    )

    @account.update!(stripe_customer_id: customer.id)
    customer
  end

  def update_account_payment_method(payment_method)
    return unless payment_method && @account

    case payment_method.type
    when 'card'
      @account.update!(
        payment_method_type: payment_method.card.brand.titleize,
        payment_method_last4: payment_method.card.last4,
        payment_method_expiry: "#{payment_method.card.exp_month}/#{payment_method.card.exp_year}"
      )
    end
  end
end
