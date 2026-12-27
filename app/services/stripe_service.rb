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

    @account.with_lock do
      if billable_subscriptions.exists?
        raise StripeError, 'You already have a subscription. Check your plan before continuing.'
      end

      pending = @account.subscriptions.where(status: 'incomplete').order(created_at: :desc).first
      if pending
        resume_subscription(pending, plan)
      else
        start_subscription(plan, payment_method_id)
      end
    end
  rescue Stripe::StripeError => e
    raise StripeError, e.message
  end

  def resume_subscription(subscription, plan)
    remote = Stripe::Subscription.retrieve(
      id: subscription.stripe_subscription_id, expand: ['latest_invoice.confirmation_secret']
    )
    unless remote.status == 'incomplete' && subscription.plan_id == plan.id
      raise StripeError, 'A previous checkout is pending. Please check your plan before continuing.'
    end

    secret = remote.latest_invoice&.confirmation_secret&.client_secret
    raise StripeError, 'Payment is still processing. Please try again later.' unless secret

    { subscription: subscription, client_secret: secret }
  end

  def billable_subscriptions
    @account.subscriptions.joins(:plan)
      .where(status: %w[active trialing past_due unpaid])
      .where('plans.price_cents > 0 OR subscriptions.stripe_subscription_id IS NOT NULL')
  end

  def start_subscription(plan, payment_method_id)
    customer = create_or_retrieve_customer

    # Attach payment method to customer
    payment_method = Stripe::PaymentMethod.attach(
      payment_method_id,
      { customer: customer.id }
    )

    # Set as default payment method
    Stripe::Customer.update(
      customer.id,
      invoice_settings: { default_payment_method: payment_method.id }
    )

    # Create subscription with expanded items for billing period data
    # Stripe API 2025-03-31: latest_invoice now has confirmation_secret instead of payment_intent
    stripe_subscription = Stripe::Subscription.create(
      customer: customer.id,
      items: [{ price: plan.stripe_price_id }],
      payment_behavior: 'default_incomplete',
      payment_settings: { save_default_payment_method: 'on_subscription' },
      expand: ['latest_invoice.confirmation_secret', 'items.data']
    )

    # Create local subscription record
    subscription = @account.subscriptions.create!(
      Subscription.stripe_attributes(stripe_subscription).merge(
        plan: plan,
        stripe_subscription_id: stripe_subscription.id,
        stripe_price_id: plan.stripe_price_id
      )
    )

    # Update account with payment method info
    update_account_payment_method(payment_method)

    {
      subscription: subscription,
      client_secret: stripe_subscription.latest_invoice&.confirmation_secret&.client_secret
    }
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
      subscription = billable_subscriptions.sole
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

    customer = create_or_retrieve_customer

    payment_method = Stripe::PaymentMethod.attach(
      payment_method_id,
      { customer: customer.id }
    )

    Stripe::Customer.update(
      customer.id,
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
