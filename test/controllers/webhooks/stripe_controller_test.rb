require 'test_helper'
require 'webmock/minitest'

module Webhooks
  class StripeControllerTest < ActionDispatch::IntegrationTest
    def setup
      @account = create(:account, stripe_customer_id: 'cus_123')
      @plan = create(:plan, stripe_price_id: 'price_123')
      @subscription = create(:subscription, account: @account, plan: @plan, stripe_subscription_id: 'sub_123')
    end

    test 'activation updates existing active keys and retries failed gateway writes' do
      @subscription.update!(status: 'incomplete')
      login_as(@account)
      4.times { post create_api_key_account_path }
      key, healthy, revoked, expired = @account.api_keys.order(:id).to_a
      revoked.revoke!
      expired.update!(expires_at: 1.day.ago)

      ApisixService.stubs(:for_environment).returns(ApisixService.new)
      url = "#{ENV.fetch('APISIX_ADMIN_URL', 'http://localhost:9180')}/apisix/admin/consumers/#{key.apisix_consumer_id}"
      consumer = { value: { plugins: { 'key-auth' => { key: 'original' }, 'limit-count' => { count: 300 } } } }
      stub_request(:get, url).to_return(body: consumer.to_json)
      write = stub_request(:put, url).with(body: hash_including(
        plugins: hash_including('key-auth' => { key: 'original' }, 'limit-count' => hash_including(count: @plan.requests_per_hour))
      )).to_return({ status: 503 }, { status: 200, body: '{}' })
      healthy_url = "#{ENV.fetch('APISIX_ADMIN_URL', 'http://localhost:9180')}/apisix/admin/consumers/#{healthy.apisix_consumer_id}"
      current = { value: { plugins: { 'limit-count' => { count: @plan.requests_per_hour, time_window: 3600 } } } }
      stub_request(:get, healthy_url).to_return({ body: consumer.to_json }, { body: current.to_json })
      healthy_write = stub_request(:put, healthy_url).to_return(body: '{}')

      event = Stripe::Event.construct_from(
        id: 'evt_activate', type: 'customer.subscription.updated',
        data: { object: { object: 'subscription', id: 'sub_123', status: 'active', cancel_at_period_end: false,
                          items: { data: [{ current_period_start: Time.current.to_i, current_period_end: 1.month.from_now.to_i }] } } }
      )
      Stripe::Webhook.stubs(:construct_event).returns(event)
      Stripe::Subscription.stubs(:retrieve).with(event.data.object.id).returns(event.data.object)
      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :internal_server_error
      assert @subscription.reload.active?
      assert_requested healthy_write, times: 1
      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :ok
      assert_requested write, times: 2
      assert_requested healthy_write, times: 1
    end

    test 'a period renewal and scheduled cancellation do not change key limits' do
      login_as(@account)
      post create_api_key_account_path
      ApisixService.expects(:for_environment).never
      event = Stripe::Event.construct_from(
        id: 'evt_period', type: 'customer.subscription.updated',
        data: { object: { object: 'subscription', id: 'sub_123', status: 'active', cancel_at_period_end: true,
                          items: { data: [{ current_period_start: Time.current.to_i, current_period_end: 2.months.from_now.to_i }] } } }
      )
      Stripe::Webhook.stubs(:construct_event).returns(event)
      Stripe::Subscription.stubs(:retrieve).with(event.data.object.id).returns(event.data.object)
      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :ok
      assert @subscription.reload.canceling?
    end

    test 'a missing gateway consumer is logged without failing cancellation' do
      login_as(@account)
      post create_api_key_account_path
      key = @account.api_keys.sole
      ApisixService.stubs(:for_environment).returns(ApisixService.new)
      url = "#{ENV.fetch('APISIX_ADMIN_URL', 'http://localhost:9180')}/apisix/admin/consumers/#{key.apisix_consumer_id}"
      stub_request(:get, url).to_return(status: 404)
      Rails.logger.expects(:warn).with("Missing APISIX consumer for API key #{key.id}")
      event = Stripe::Event.construct_from(
        id: 'evt_missing', type: 'customer.subscription.deleted',
        data: { object: { object: 'subscription', id: 'sub_123', ended_at: Time.current.to_i } }
      )
      Stripe::Webhook.stubs(:construct_event).returns(event)
      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :ok
      assert_not_requested :put, url
    end

    test 'cancellation restores the account fallback limit' do
      gateway = ApisixStubService.new
      ApisixService.stubs(:for_environment).returns(gateway)
      login_as(@account)
      post create_api_key_account_path
      key = @account.api_keys.sole
      event = Stripe::Event.construct_from(
        id: 'evt_cancel', type: 'customer.subscription.deleted',
        data: { object: { object: 'subscription', id: 'sub_123', ended_at: Time.current.to_i } }
      )
      Stripe::Webhook.stubs(:construct_event).returns(event)
      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :ok
      assert_equal @account.plan_requests, gateway.get_consumer(key.apisix_consumer_id).dig('value', :plugins, :'limit-count', :count)
    end

    test 'rejects webhooks with invalid signature' do
      payload = { type: 'customer.subscription.updated' }.to_json

      Stripe::Webhook.expects(:construct_event).raises(Stripe::SignatureVerificationError.new('message', 'sig'))

      post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }

      assert_response :bad_request
      json = JSON.parse(response.body)
      assert_equal 'Invalid signature', json['error']
    end

    test 'stores all events in database' do
    # Mock Stripe API 2025+ structure with items
    item = mock('subscription_item')
    item.stubs(:current_period_start).returns(Time.current.to_i)
    item.stubs(:current_period_end).returns(1.month.from_now.to_i)

    items = mock('items')
    items.stubs(:data).returns([item])

    stripe_subscription = mock('subscription')
    stripe_subscription.stubs(:id).returns('sub_123')
    stripe_subscription.stubs(:status).returns('active')
    stripe_subscription.stubs(:items).returns(items)
    stripe_subscription.stubs(:cancel_at_period_end).returns(false)

    event_data = mock('event_data')
    event_data.stubs(:object).returns(stripe_subscription)

    event = mock('event')
    event.stubs(:id).returns('evt_test_123')
    event.stubs(:type).returns('customer.subscription.updated')
    event.stubs(:data).returns(event_data)
    event.stubs(:to_hash).returns({ 'id' => 'evt_test_123', 'type' => 'customer.subscription.updated' })

    Stripe::Webhook.expects(:construct_event).returns(event)

    assert_difference 'StripeEvent.count', 1 do
      payload = { type: 'customer.subscription.updated' }.to_json
      post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }
    end

    assert_response :ok
    stripe_event = StripeEvent.last
    assert_equal 'evt_test_123', stripe_event.event_id
    assert_equal 'customer.subscription.updated', stripe_event.event_type
    assert_equal 'processed', stripe_event.status
    assert_not_nil stripe_event.processed_at
  end

  test 'marks event as failed when processing fails' do
    event_data = mock('event_data')
    event_data.stubs(:object).raises(StandardError.new('Test error'))

    event = mock('event')
    event.stubs(:id).returns('evt_test_fail')
    event.stubs(:type).returns('customer.subscription.updated')
    event.stubs(:data).returns(event_data)
    event.stubs(:to_hash).returns({ 'id' => 'evt_test_fail', 'type' => 'customer.subscription.updated' })

    Stripe::Webhook.expects(:construct_event).returns(event)

    assert_difference 'StripeEvent.count', 1 do
      payload = { type: 'customer.subscription.updated' }.to_json
      post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }
    end

    assert_response :internal_server_error
    stripe_event = StripeEvent.last
    assert_equal 'failed', stripe_event.status
    assert_not_nil stripe_event.error_message
    assert_includes stripe_event.error_message, 'Test error'
  end

  test 'does not create duplicate events' do
    stripe_subscription = mock('subscription')
    stripe_subscription.stubs(:id).returns('sub_123')
    stripe_subscription.stubs(:status).returns('active')
    stripe_subscription.stubs(:cancel_at_period_end).returns(false)

    item = mock('subscription_item')
    item.stubs(:current_period_start).returns(Time.current.to_i)
    item.stubs(:current_period_end).returns(1.month.from_now.to_i)

    items = mock('items')
    items.stubs(:data).returns([item])
    stripe_subscription.stubs(:items).returns(items)

    event_data = mock('event_data')
    event_data.stubs(:object).returns(stripe_subscription)

    event = mock('event')
    event.stubs(:id).returns('evt_duplicate')
    event.stubs(:type).returns('customer.subscription.updated')
    event.stubs(:data).returns(event_data)
    event.stubs(:to_hash).returns({ 'id' => 'evt_duplicate', 'type' => 'customer.subscription.updated' })

    Stripe::Webhook.expects(:construct_event).twice.returns(event)

    # First webhook
    assert_difference 'StripeEvent.count', 1 do
      payload = { type: 'customer.subscription.updated' }.to_json
      post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }
    end

    # Same webhook again (Stripe retry)
    assert_no_difference 'StripeEvent.count' do
      payload = { type: 'customer.subscription.updated' }.to_json
      post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }
    end
  end

  test 'handles customer.subscription.updated event' do
      # Mock Stripe API 2025+ structure with items
      item = mock('subscription_item')
      item.stubs(:current_period_start).returns(Time.current.to_i)
      item.stubs(:current_period_end).returns(1.month.from_now.to_i)

      items = mock('items')
      items.stubs(:data).returns([item])

      stripe_subscription = mock('subscription')
      stripe_subscription.stubs(:id).returns('sub_123')
      stripe_subscription.stubs(:status).returns('active')
      stripe_subscription.stubs(:items).returns(items)
      stripe_subscription.stubs(:cancel_at_period_end).returns(false)

      event_data = mock('event_data')
      event_data.stubs(:object).returns(stripe_subscription)

      event = mock('event')
      event.stubs(:id).returns('evt_updated_123')
      event.stubs(:type).returns('customer.subscription.updated')
      event.stubs(:data).returns(event_data)
      event.stubs(:to_hash).returns({ 'id' => 'evt_updated_123', 'type' => 'customer.subscription.updated' })

      Stripe::Webhook.expects(:construct_event).returns(event)

      payload = { type: 'customer.subscription.updated' }.to_json
      post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }

      assert_response :ok
    end

    test 'a changed subscription price updates the plan shown to the customer' do
      new_plan = create(:plan, :enterprise, stripe_price_id: 'price_enterprise')
      @subscription.update!(stripe_price_id: @plan.stripe_price_id)
      change = subscription_event(new_plan.stripe_price_id, canceling: true)
      current = subscription_event(new_plan.stripe_price_id)
      Stripe::Subscription.expects(:retrieve).with('sub_123').returns(current.data.object)
      Stripe::Webhook.stubs(:construct_event).returns(change)

      post '/webhooks/stripe', params: change.to_json, as: :json
      assert_response :ok
      assert_equal new_plan.stripe_price_id, @subscription.reload.stripe_price_id
      assert_not @subscription.canceling?
      assert_equal new_plan, @account.plan
      login_as(@account)
      get plan_account_path
      assert_select '.well h3', text: new_plan.name
    end

    test 'a late webhook cannot revert the current price' do
      previous = create(:plan, :enterprise, stripe_price_id: 'price_old')
      @subscription.update!(stripe_price_id: @plan.stripe_price_id)
      late = subscription_event(previous.stripe_price_id)
      Stripe::Webhook.stubs(:construct_event).returns(late)
      Stripe::Subscription.expects(:retrieve).with('sub_123').returns(subscription_event(@plan.stripe_price_id).data.object)

      post '/webhooks/stripe', params: late.to_json, as: :json
      assert_response :ok
      assert_equal @plan, @subscription.reload.plan
      assert_equal @plan.stripe_price_id, @subscription.stripe_price_id
    end

    test 'an unknown price preserves the plan while syncing cancellation' do
      @subscription.update!(stripe_price_id: @plan.stripe_price_id)
      event = subscription_event('price_unknown', canceling: true)
      Stripe::Webhook.stubs(:construct_event).returns(event)
      Stripe::Subscription.expects(:retrieve).with('sub_123').returns(event.data.object)

      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :ok
      assert @subscription.reload.canceling?
      assert_equal @plan, @subscription.plan
      assert_equal @plan.stripe_price_id, @subscription.stripe_price_id
    end

    test 'a delayed same-price update cannot reactivate a deleted subscription' do
      @subscription.update!(stripe_price_id: @plan.stripe_price_id)
      deleted = Stripe::Event.construct_from(
        id: 'evt_deleted', type: 'customer.subscription.deleted',
        data: { object: { object: 'subscription', id: 'sub_123', ended_at: Time.current.to_i } }
      )
      late = subscription_event(@plan.stripe_price_id)
      Stripe::Webhook.stubs(:construct_event).returns(deleted, late)
      Stripe::Subscription.expects(:retrieve).never
      [deleted, late].each do |event|
        post '/webhooks/stripe', params: event.to_json, as: :json
        assert_response :ok
      end
      assert @subscription.reload.canceled?
      assert_nil @account.plan
    end

    test 'a stale creation event cannot undo a scheduled cancellation at the same price' do
      @subscription.update!(stripe_price_id: @plan.stripe_price_id, cancel_at_period_end: true)
      event = subscription_event(@plan.stripe_price_id, type: 'customer.subscription.created')
      current = subscription_event(@plan.stripe_price_id, canceling: true)
      Stripe::Subscription.expects(:retrieve).with('sub_123').returns(current.data.object)
      Stripe::Webhook.stubs(:construct_event).returns(event)
      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :ok
      assert @subscription.reload.canceling?
    end

    test 'unchanged and unmapped prices do not trigger a lookup or reassign a local plan' do
      local = create(:plan, :enterprise)
      @subscription.update!(plan: local, stripe_price_id: @plan.stripe_price_id)
      Stripe::Subscription.expects(:retrieve).never
      [@plan.stripe_price_id, 'price_unknown'].each do |price|
        event = subscription_event(price)
        Stripe::Webhook.stubs(:construct_event).returns(event)
        post '/webhooks/stripe', params: event.to_json, as: :json
        assert_response :ok
        assert_equal local, @subscription.reload.plan
        assert_equal @plan.stripe_price_id, @subscription.stripe_price_id
      end
    end

    test 'an ID-only delivery retrieves once and keeps the plan for multiple items' do
      @subscription.update!(stripe_price_id: @plan.stripe_price_id)
      other = create(:plan, :enterprise, stripe_price_id: 'price_other')
      current = subscription_event(other.stripe_price_id, canceling: true).data.object
      current.items.data << subscription_event(@plan.stripe_price_id).data.object.items.data.first
      event = Stripe::Event.construct_from(id: 'evt_thin', type: 'customer.subscription.updated', data: { object: 'sub_123' })
      Stripe::Webhook.stubs(:construct_event).returns(event)
      Stripe::Subscription.expects(:retrieve).with('sub_123').once.returns(current)

      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :ok
      assert @subscription.reload.canceling?
      assert_equal @plan, @subscription.plan
      assert_equal @plan.stripe_price_id, @subscription.stripe_price_id
    end

    test 'Stripe failure leaves the subscription unchanged until retry' do
      new_plan = create(:plan, :enterprise, stripe_price_id: 'price_enterprise')
      @subscription.update!(stripe_price_id: @plan.stripe_price_id)
      event = subscription_event(new_plan.stripe_price_id, canceling: true)
      Stripe::Webhook.stubs(:construct_event).returns(event)
      Stripe::Subscription.expects(:retrieve).twice.raises(Stripe::APIConnectionError.new('offline')).then.returns(event.data.object)
      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :internal_server_error
      assert StripeEvent.find_by!(event_id: event.id).failed?
      assert_not @subscription.reload.canceling?
      assert_equal @plan, @subscription.plan
      post '/webhooks/stripe', params: event.to_json, as: :json
      assert_response :ok
      assert_equal new_plan, @subscription.reload.plan
      assert @subscription.canceling?
    end

    def subscription_event(price_id, canceling: false, type: 'customer.subscription.updated')
      Stripe::Event.construct_from(
        id: "evt_#{price_id}", type: type,
        data: { object: {
          object: 'subscription', id: 'sub_123', status: 'active', cancel_at_period_end: canceling,
          items: { object: 'list', data: [{
            object: 'subscription_item', price: { object: 'price', id: price_id },
            current_period_start: @subscription.current_period_start.to_i, current_period_end: @subscription.current_period_end.to_i
          }] }
        } }
      )
    end

    test 'handles customer.subscription.deleted event' do
      stripe_subscription = mock('subscription')
      stripe_subscription.stubs(:id).returns('sub_123')
      stripe_subscription.stubs(:ended_at).returns(Time.current.to_i)

      event_data = mock('event_data')
      event_data.stubs(:object).returns(stripe_subscription)

      event = mock('event')
      event.stubs(:id).returns('evt_deleted_123')
      event.stubs(:type).returns('customer.subscription.deleted')
      event.stubs(:data).returns(event_data)
      event.stubs(:to_hash).returns({ 'id' => 'evt_deleted_123', 'type' => 'customer.subscription.deleted' })

      Stripe::Webhook.expects(:construct_event).returns(event)

      payload = { type: 'customer.subscription.deleted' }.to_json
      post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }

      assert_response :ok
      assert_equal 'canceled', @subscription.reload.status
    end

    test 'handles invoice.payment_succeeded event' do
      stripe_invoice = mock('invoice')
      stripe_invoice.stubs(:id).returns('in_123')
      stripe_invoice.stubs(:customer).returns('cus_123')
      stripe_invoice.stubs(:number).returns('INV-001')
      stripe_invoice.stubs(:status).returns('paid')
      stripe_invoice.stubs(:amount_due).returns(1000)
      stripe_invoice.stubs(:amount_paid).returns(1000)
      stripe_invoice.stubs(:currency).returns('usd')
      stripe_invoice.stubs(:period_start).returns(Time.current.to_i)
      stripe_invoice.stubs(:period_end).returns(1.month.from_now.to_i)
      stripe_invoice.stubs(:due_date).returns(nil)
      stripe_invoice.stubs(:hosted_invoice_url).returns('https://invoice.stripe.com/i/123')
      stripe_invoice.stubs(:invoice_pdf).returns('https://invoice.stripe.com/i/123/pdf')

      subscription_details = mock('subscription_details')
      subscription_details.stubs(:subscription).returns('sub_123')
      parent = mock('parent')
      parent.stubs(:subscription_details).returns(subscription_details)
      stripe_invoice.stubs(:parent).returns(parent)

      status_transitions = mock('status_transitions')
      status_transitions.stubs(:paid_at).returns(Time.current.to_i)
      stripe_invoice.stubs(:status_transitions).returns(status_transitions)

      event_data = mock('event_data')
      event_data.stubs(:object).returns(stripe_invoice)

      event = mock('event')
      event.stubs(:id).returns('evt_invoice_paid_123')
      event.stubs(:type).returns('invoice.payment_succeeded')
      event.stubs(:data).returns(event_data)
      event.stubs(:to_hash).returns({ 'id' => 'evt_invoice_paid_123', 'type' => 'invoice.payment_succeeded' })

      Stripe::Webhook.expects(:construct_event).returns(event)

      assert_difference '@account.invoices.count', 1 do
        payload = { type: 'invoice.payment_succeeded' }.to_json
        post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }
      end

      assert_response :ok
      invoice = @account.invoices.last
      assert_equal 'paid', invoice.status
      assert_equal 1000, invoice.amount_due_cents
      assert_equal @subscription, invoice.subscription
    end

    test 'handles invoice.payment_failed event' do
      stripe_invoice = mock('invoice')
      stripe_invoice.stubs(:id).returns('in_123')
      stripe_invoice.stubs(:customer).returns('cus_123')
      stripe_invoice.stubs(:number).returns('INV-001')
      stripe_invoice.stubs(:status).returns('open')
      stripe_invoice.stubs(:amount_due).returns(1000)
      stripe_invoice.stubs(:amount_paid).returns(0)
      stripe_invoice.stubs(:currency).returns('usd')
      stripe_invoice.stubs(:period_start).returns(Time.current.to_i)
      stripe_invoice.stubs(:period_end).returns(1.month.from_now.to_i)
      stripe_invoice.stubs(:due_date).returns(1.week.from_now.to_i)
      stripe_invoice.stubs(:hosted_invoice_url).returns('https://invoice.stripe.com/i/123')
      stripe_invoice.stubs(:invoice_pdf).returns('https://invoice.stripe.com/i/123/pdf')
      stripe_invoice.stubs(:status_transitions).returns(nil)

      subscription_details = mock('subscription_details')
      subscription_details.stubs(:subscription).returns('sub_123')
      parent = mock('parent')
      parent.stubs(:subscription_details).returns(subscription_details)
      stripe_invoice.stubs(:parent).returns(parent)

      event_data = mock('event_data')
      event_data.stubs(:object).returns(stripe_invoice)

      event = mock('event')
      event.stubs(:id).returns('evt_invoice_failed_123')
      event.stubs(:type).returns('invoice.payment_failed')
      event.stubs(:data).returns(event_data)
      event.stubs(:to_hash).returns({ 'id' => 'evt_invoice_failed_123', 'type' => 'invoice.payment_failed' })

      Stripe::Webhook.expects(:construct_event).returns(event)

      assert_difference '@account.invoices.count', 1 do
        payload = { type: 'invoice.payment_failed' }.to_json
        post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }
      end

      assert_response :ok
      invoice = @account.invoices.last
      assert_equal 'open', invoice.status
    end

    test 'handles unrecognized event types gracefully' do
      event = mock('event')
      event.stubs(:id).returns('evt_unknown_123')
      event.stubs(:type).returns('unknown.event.type')
      event.stubs(:to_hash).returns({ 'id' => 'evt_unknown_123', 'type' => 'unknown.event.type' })

      Stripe::Webhook.expects(:construct_event).returns(event)

      payload = { type: 'unknown.event.type' }.to_json
      post '/webhooks/stripe', params: payload, headers: { 'Content-Type' => 'application/json' }

      assert_response :ok
    end
  end
end
