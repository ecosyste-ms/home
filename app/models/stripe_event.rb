class StripeEvent < ApplicationRecord
  validates :event_id, presence: true, uniqueness: true
  validates :event_type, presence: true
  validates :status, presence: true, inclusion: { in: %w[pending processed failed] }

  scope :pending, -> { where(status: 'pending') }
  scope :processed, -> { where(status: 'processed') }
  scope :failed, -> { where(status: 'failed') }
  scope :recent, -> { order(created_at: :desc) }
  scope :by_type, ->(type) { where(event_type: type) }

  def pending?
    status == 'pending'
  end

  def processed?
    status == 'processed'
  end

  def failed?
    status == 'failed'
  end

  def checkout_event?
    return false if processed?

    # Checkout may already have committed the plan before a gateway error.
    return true if event_type == 'customer.subscription.created'

    previous = item_price_id(data.dig('data', 'previous_attributes'))
    previous.present? && previous != item_price_id(data.dig('data', 'object'))
  end

  def item_price_id(attributes)
    return unless attributes.is_a?(Hash)

    price = attributes.dig('items', 'data', 0, 'price')
    price.is_a?(Hash) ? price['id'] : price
  end

  def mark_as_processed!
    update!(status: 'processed', processed_at: Time.current)
  end

  def mark_as_failed!(error)
    update!(
      status: 'failed',
      processed_at: Time.current,
      error_message: error.message
    )
  end
end
