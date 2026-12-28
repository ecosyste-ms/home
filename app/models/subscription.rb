class Subscription < ApplicationRecord
  belongs_to :account
  belongs_to :plan
  belongs_to :scheduled_plan, class_name: 'Plan', optional: true
  has_many :invoices, dependent: :nullify

  validates :status, presence: true, inclusion: {
    in: %w[active trialing past_due canceled incomplete incomplete_expired unpaid]
  }

  scope :active, -> { where(status: 'active') }
  scope :trialing, -> { where(status: 'trialing') }
  scope :current, -> { where(status: ['active', 'trialing']).order(created_at: :desc) }

  after_save_commit :sync_plan_limits, if: :limits_changed?

  def limits_changed?
    was_current = %w[active trialing].include?(status_before_last_save)
    current = active? || trialing?
    was_current != current || (current && saved_change_to_plan_id?)
  end

  def apply_webhook(remote, event)
    @processing_webhook = true
    if event.event_type == 'customer.subscription.deleted'
      update!(status: 'canceled', ended_at: Time.at(remote.ended_at || Time.current.to_i))
    else
      sync_from_stripe(remote)
    end
    if limits_changed? || event.failed? || ((active? || trialing?) && event.checkout_event?)
      account.sync_api_key_limits
    end
  ensure
    @processing_webhook = false
  end

  def sync_plan_limits
    account.sync_api_key_limits unless @processing_webhook
  rescue ApisixService::ApisixError => e
    # A gateway failure must not turn a completed payment into a failed checkout.
    Rails.logger.error "Failed to sync API key limits for account #{account_id}: #{e.message}"
  end

  def trialing?
    status == 'trialing'
  end

  def active?
    status == 'active'
  end

  def past_due?
    status == 'past_due'
  end

  def canceled?
    status == 'canceled'
  end

  def canceling?
    cancel_at_period_end?
  end

  def schedule_plan_change(new_plan)
    update(
      scheduled_plan: new_plan,
      scheduled_change_date: current_period_end
    )
  end

  def cancel_scheduled_change
    update(scheduled_plan: nil, scheduled_change_date: nil)
  end

  def cancel_at_period_end!
    update(cancel_at_period_end: true, canceled_at: Time.current)
  end

  def cancel_immediately!
    update(
      status: 'canceled',
      canceled_at: Time.current,
      ended_at: Time.current
    )
  end

  def reactivate!
    update(cancel_at_period_end: false, canceled_at: nil) if canceling?
  end

  WebhookSnapshot = Data.define(:object) do
    def id
      object.is_a?(String) ? object : object.id
    end
  end

  def sync_from_stripe(source)
    with_lock do
      next if canceled? || status == 'incomplete_expired'

      remote = source
      if source.is_a?(WebhookSnapshot)
        next unless source.object.is_a?(String) || snapshot_changed?(source.object)

        # Overlapping deliveries must read Stripe in the same order they save.
        remote = Stripe::Subscription.retrieve(stripe_subscription_id)
      end
      update!(self.class.stripe_attributes(remote).merge(plan_attributes(remote)))
    end
  end

  def snapshot_changed?(snapshot)
    price_id = self.class.item_price_id(snapshot)
    return true if price_id.present? && price_id != stripe_price_id && Plan.exists?(stripe_price_id: price_id)

    self.class.stripe_attributes(snapshot).any? do |field, value|
      stored = self[field]
      value.is_a?(Time) && stored ? stored.to_i != value.to_i : stored != value
    end
  end

  def plan_attributes(remote)
    price_id = self.class.item_price_id(remote)
    return {} if price_id.blank? || price_id == stripe_price_id

    matching_plan = Plan.find_by(stripe_price_id: price_id)
    return { plan: matching_plan, stripe_price_id: price_id } if matching_plan

    Rails.logger.warn "No local plan for Stripe price #{price_id} on subscription #{id}"
    {}
  end

  def self.item_price_id(stripe_subscription)
    items = stripe_subscription.items&.data
    return unless items&.one?

    price = items.first.try(:price)
    price.is_a?(String) ? price : price&.id
  end

  def self.stripe_attributes(stripe_subscription)
    # Stripe API 2025-03-31 moved current_period_start/end from subscription to items
    # Extract billing period from first subscription item
    first_item = stripe_subscription.items&.data&.first

    {
      status: stripe_subscription.status,
      current_period_start: first_item&.current_period_start ? Time.at(first_item.current_period_start) : nil,
      current_period_end: first_item&.current_period_end ? Time.at(first_item.current_period_end) : nil,
      cancel_at_period_end: stripe_subscription.cancel_at_period_end || false
    }
  end
end
