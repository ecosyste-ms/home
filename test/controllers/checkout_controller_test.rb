require 'test_helper'

class CheckoutControllerTest < ActionDispatch::IntegrationTest
  def setup
    @account = create(:account)
    @plan = create(:plan, stripe_price_id: 'price_123', price_cents: 1000)
  end

  test 'new requires authentication' do
    get checkout_path(@plan)
    assert_redirected_to login_path
  end

  test 'new renders checkout page' do
    login_as(@account)
    get checkout_path(@plan)
    assert_response :success
    assert_template 'checkout/new'
    assert_select 'h1', text: /Complete your order/
  end

  test 'new redirects if already on plan' do
    subscription = create(:subscription, account: @account, plan: @plan)
    login_as(@account)

    get checkout_path(@plan)
    assert_redirected_to plan_account_path
  end

  test 'new redirects if plan not found' do
    login_as(@account)

    get checkout_path(plan_id: 99999)
    assert_redirected_to plan_account_path
  end

  test 'changing paid plans replaces the existing Stripe item and rejects a stale checkout' do
    login_as(@account)
    old_plan = create(:plan, :enterprise, stripe_price_id: 'price_old')
    subscription = create(:subscription, account: @account, plan: old_plan, stripe_subscription_id: 'sub_existing')
    get checkout_path(@plan)
    assert_response :success
    assert_select 'form[action=?] input[value=patch]', checkout_path(@plan)
    assert_select '#checkout-form', count: 0

    Stripe::Subscription.expects(:create).never
    Stripe::Subscription.expects(:retrieve).with('sub_existing').returns(
      Stripe::Subscription.construct_from(items: { data: [{ id: 'si_existing', quantity: 1 }] })
    )
    period_end = 15.days.from_now.to_i
    Stripe::Subscription.expects(:update).with('sub_existing', {
      items: [{ id: 'si_existing', price: 'price_123', quantity: 1 }],
      payment_behavior: 'error_if_incomplete', proration_behavior: 'create_prorations'
    }).returns(Stripe::Subscription.construct_from(
      status: 'active', cancel_at_period_end: false,
      items: { data: [{ current_period_start: Time.current.to_i, current_period_end: period_end }] }
    ))

    assert_no_difference 'Subscription.count' do
      patch checkout_path(@plan)
      assert_redirected_to plan_account_path
      assert_equal @plan, subscription.reload.plan
      assert_equal period_end, subscription.current_period_end.to_i
      post create_checkout_path(old_plan), params: { payment_method_id: 'pm_stale' }, as: :json
      assert_response :unprocessable_content
    end
  end

  test 'a declined plan change keeps the original subscription' do
    login_as(@account)
    subscription = create(:subscription, account: @account, plan: create(:plan, :enterprise), stripe_subscription_id: 'sub_existing')
    Stripe::Subscription.expects(:retrieve).returns(
      Stripe::Subscription.construct_from(items: { data: [{ id: 'si_existing', quantity: 1 }] })
    )
    Stripe::Subscription.expects(:update).raises(Stripe::StripeError.new('Payment failed'))

    patch checkout_path(@plan)
    assert_redirected_to plan_account_path
    assert_equal 'Payment failed', flash[:alert]
    assert_equal subscription.plan, @account.plan
  end

  test 'retrying payment confirms the same incomplete subscription' do
    login_as(@account)
    @account.update!(stripe_customer_id: 'cus_retry', payment_method_last4: '1111')
    expect_card_update
    create(:subscription, account: @account, plan: @plan, status: 'incomplete', stripe_subscription_id: 'sub_pending')
    Stripe::Subscription.expects(:create).never
    Stripe::Subscription.expects(:retrieve).with(id: 'sub_pending', expand: ['latest_invoice.confirmation_secret']).returns(
      Stripe::Subscription.construct_from(status: 'incomplete', latest_invoice: { confirmation_secret: { client_secret: 'pi_retry' } })
    )

    post create_checkout_path(@plan), params: { payment_method_id: 'pm_retry' }, as: :json
    assert_response :success
    assert_equal 'pi_retry', response.parsed_body['client_secret']
    get billing_account_path
    assert_select 'code', text: '4242'
  end

  def expect_card_update
    Stripe::PaymentMethod.expects(:attach).with('pm_retry', { customer: 'cus_retry' }).returns(
      Stripe::PaymentMethod.construct_from(id: 'pm_retry', type: 'card',
        card: { brand: 'visa', last4: '4242', exp_month: 12, exp_year: 2030 })
    )
    Stripe::Customer.expects(:update).with('cus_retry', invoice_settings: { default_payment_method: 'pm_retry' })
  end

  def remote_subscription(status, id: 'sub_pending')
    Stripe::Subscription.construct_from(
      id: id, status: status, cancel_at_period_end: false, latest_invoice: nil,
      metadata: { checkout_account_id: @account.id.to_s },
      items: { data: [{ price: { id: @plan.stripe_price_id }, current_period_start: nil, current_period_end: nil }] }
    )
  end

  def stripe_subscriptions(*subscriptions)
    list = Stripe::ListObject.construct_from(object: 'list', has_more: false, data: subscriptions)
    Stripe::Subscription.expects(:list).with(has_entry(customer: 'cus_retry')).returns(list)
  end

  test 'overdue customers go to billing before entering card details' do
    login_as(@account)
    subscription = create(:subscription, account: @account, plan: create(:plan, :enterprise))
    %w[past_due unpaid].each do |status|
      subscription.update!(status: status)
      get checkout_path(@plan)
      assert_redirected_to billing_account_path
      post create_checkout_path(@plan), as: :json
      assert_response :unprocessable_content
      patch checkout_path(@plan)
      assert_redirected_to plan_account_path
      assert_match(/outstanding bill/, flash[:alert])
    end
  end

  test 'an incomplete checkout can be replaced with a different plan' do
    login_as(@account)
    @account.update!(stripe_customer_id: 'cus_retry')
    pending = create(:subscription, account: @account, plan: create(:plan, :enterprise),
                     status: 'incomplete', stripe_subscription_id: 'sub_pending')
    Stripe::Subscription.expects(:retrieve).returns(remote_subscription('incomplete'))
    expect_card_update
    Stripe::Subscription.expects(:cancel).with('sub_pending')
    Stripe::Subscription.expects(:create).returns(remote_subscription('active', id: 'sub_new'))

    post create_checkout_path(@plan), params: { payment_method_id: 'pm_retry' }, as: :json
    assert_response :success
    assert pending.reload.canceled?
    assert_equal @plan, @account.plan
  end

  test 'a missed activation webhook is reconciled without taking another payment' do
    login_as(@account)
    @account.update!(stripe_customer_id: 'cus_retry')
    pending = create(:subscription, account: @account, plan: @plan, status: 'incomplete',
                     stripe_subscription_id: 'sub_pending', stripe_price_id: @plan.stripe_price_id)
    Stripe::Subscription.expects(:retrieve).returns(remote_subscription('active'))
    Stripe::Subscription.expects(:create).never
    post create_checkout_path(@plan), params: { payment_method_id: 'pm_retry' }, as: :json
    assert_response :unprocessable_content
    assert pending.reload.active?
  end

  test 'a missed expiry webhook allows a fresh checkout' do
    login_as(@account)
    @account.update!(stripe_customer_id: 'cus_retry')
    pending = create(:subscription, account: @account, plan: @plan, status: 'incomplete',
                     stripe_subscription_id: 'sub_pending', stripe_price_id: @plan.stripe_price_id)
    Stripe::Subscription.expects(:retrieve).returns(remote_subscription('incomplete_expired'))
    stripe_subscriptions
    expect_card_update
    Stripe::Subscription.expects(:create).returns(remote_subscription('active', id: 'sub_new'))

    post create_checkout_path(@plan), params: { payment_method_id: 'pm_retry' }, as: :json
    assert_response :success
    assert_equal 'incomplete_expired', pending.reload.status
    assert_equal @plan, @account.plan
  end

  test 'retry recovers the Stripe subscription after local persistence fails' do
    login_as(@account)
    Stripe::Customer.expects(:create).once.returns(Stripe::Customer.construct_from(id: 'cus_retry'))
    expect_card_update
    remote = remote_subscription('active')
    Stripe::Subscription.expects(:create).once.returns(remote)
    Subscription.any_instance.stubs(:save!).raises(ActiveRecord::RecordInvalid.new)
    post create_checkout_path(@plan), params: { payment_method_id: 'pm_retry' }, as: :json
    assert_response :internal_server_error
    assert_equal 'cus_retry', @account.reload.stripe_customer_id
    assert_empty @account.subscriptions

    Subscription.any_instance.unstub(:save!)
    stripe_subscriptions(remote)
    post create_checkout_path(@plan), params: { payment_method_id: 'pm_retry' }, as: :json
    assert_response :unprocessable_content
    assert_equal 'sub_pending', @account.subscriptions.sole.stripe_subscription_id
  end

  test 'an invalid payment method does not lose the new customer on retry' do
    login_as(@account)
    Stripe::Customer.expects(:create).once.returns(Stripe::Customer.construct_from(id: 'cus_retry'))
    Stripe::PaymentMethod.expects(:attach).with('pm_bad', { customer: 'cus_retry' }).raises(Stripe::StripeError.new('Invalid card'))
    post create_checkout_path(@plan), params: { payment_method_id: 'pm_bad' }, as: :json
    assert_response :unprocessable_content
    assert_equal 'cus_retry', @account.reload.stripe_customer_id

    stripe_subscriptions
    expect_card_update
    Stripe::Subscription.expects(:create).returns(remote_subscription('active'))
    post create_checkout_path(@plan), params: { payment_method_id: 'pm_retry' }, as: :json
    assert_response :success
    assert_equal @plan, @account.plan
  end

  test 'plan changes require exactly one billable subscription and a different target plan' do
    login_as(@account)
    Stripe::Subscription.expects(:update).never
    patch checkout_path(@plan)
    assert_redirected_to plan_account_path
    assert_match(/contact support/, flash[:alert])

    create(:subscription, account: @account, plan: @plan, stripe_subscription_id: 'sub_first')
    patch checkout_path(@plan)
    assert_match(/already subscribed/, flash[:alert])

    create(:subscription, account: @account, plan: create(:plan, :enterprise), stripe_subscription_id: 'sub_second')
    patch checkout_path(@plan)
    assert_match(/contact support/, flash[:alert])
  end

  test 'multiple Stripe items require support rather than guessing which item to replace' do
    login_as(@account)
    create(:subscription, account: @account, plan: create(:plan, :enterprise), stripe_subscription_id: 'sub_multi')
    Stripe::Subscription.expects(:retrieve).returns(
      Stripe::Subscription.construct_from(items: { data: [{ id: 'si_first' }, { id: 'si_second' }] })
    )
    Stripe::Subscription.expects(:update).never
    patch checkout_path(@plan)
    assert_redirected_to plan_account_path
    assert_match(/contact support/, flash[:alert])
  end

  test 'create successfully creates subscription' do
    login_as(@account)

    stripe_service = mock('stripe_service')
    subscription = create(:subscription, account: @account, plan: @plan)
    stripe_service.expects(:create_subscription).returns({
      subscription: subscription,
      client_secret: nil
    })

    StripeService.expects(:new).with(@account).returns(stripe_service)

    post create_checkout_path(@plan), params: { payment_method_id: 'pm_123' }, as: :json

    assert_response :success
    json = JSON.parse(response.body)
    assert json['success']
    assert_equal checkout_success_path, json['redirect_url']
  end

  test 'create returns client_secret when payment requires action' do
    login_as(@account)

    stripe_service = mock('stripe_service')
    subscription = create(:subscription, account: @account, plan: @plan)
    stripe_service.expects(:create_subscription).returns({
      subscription: subscription,
      client_secret: 'pi_secret_123'
    })

    StripeService.expects(:new).with(@account).returns(stripe_service)

    post create_checkout_path(@plan), params: { payment_method_id: 'pm_123' }, as: :json

    assert_response :success
    json = JSON.parse(response.body)
    assert json['requires_action']
    assert_equal 'pi_secret_123', json['client_secret']
  end

  test 'create handles stripe errors' do
    login_as(@account)

    stripe_service = mock('stripe_service')
    stripe_service.expects(:create_subscription).raises(StripeService::StripeError.new('Card declined'))

    StripeService.expects(:new).with(@account).returns(stripe_service)

    post create_checkout_path(@plan), params: { payment_method_id: 'pm_123' }, as: :json

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal 'Card declined', json['error']
  end

  test 'success requires authentication' do
    get checkout_success_path
    assert_redirected_to login_path
  end

  def stub_active_checkout
    login_as(@account)
    post create_api_key_account_path
    Stripe::Customer.stubs(:create).returns(Stripe::Customer.construct_from(id: 'cus_checkout'))
    Stripe::PaymentMethod.stubs(:attach).returns(Stripe::PaymentMethod.construct_from(
      id: 'pm_checkout', type: 'card', card: { brand: 'visa', last4: '4242', exp_month: 1, exp_year: 2030 }
    ))
    Stripe::Customer.stubs(:update)
    Stripe::Subscription.stubs(:create).returns(Stripe::Subscription.construct_from(
      id: 'sub_checkout', status: 'active', cancel_at_period_end: false, latest_invoice: nil,
      items: { data: [{ current_period_start: Time.current.to_i, current_period_end: 1.month.from_now.to_i }] }
    ))
  end

  test 'an immediately active checkout updates keys issued before purchase' do
    gateway = ApisixStubService.new
    ApisixService.stubs(:for_environment).returns(gateway)
    stub_active_checkout
    key = @account.api_keys.sole

    post create_checkout_path(@plan), params: { payment_method_id: 'pm_checkout' }, as: :json
    assert_response :success
    assert_equal @plan, @account.plan
    assert_equal @plan.requests_per_hour, gateway.get_consumer(key.apisix_consumer_id).dig('value', :plugins, :'limit-count', :count)
  end

  test 'a gateway outage does not fail checkout and the creation webhook retries the sync' do
    gateway = ApisixStubService.new
    ApisixService.stubs(:for_environment).returns(gateway)
    stub_active_checkout
    key = @account.api_keys.sole
    gateway.stubs(:update_consumer_rate_limit).raises(ApisixStubService::ConnectionError.new('Offline'))
    post create_checkout_path(@plan), params: { payment_method_id: 'pm_checkout' }, as: :json
    assert_response :success
    assert_equal @plan, @account.plan

    gateway.unstub(:update_consumer_rate_limit)
    event = Stripe::Event.construct_from(
      id: 'evt_checkout', type: 'customer.subscription.created',
      data: { object: { object: 'subscription', id: 'sub_checkout', status: 'active',
                        cancel_at_period_end: false, items: { data: [] } } }
    )
    Stripe::Webhook.stubs(:construct_event).returns(event)
    Stripe::Subscription.stubs(:retrieve).with(event.data.object.id).returns(event.data.object)
    post '/webhooks/stripe', params: event.to_json, as: :json
    assert_response :ok
    assert_equal @plan.requests_per_hour, gateway.get_consumer(key.apisix_consumer_id).dig('value', :plugins, :'limit-count', :count)
  end

  test 'success renders page with plan info' do
    subscription = create(:subscription, account: @account, plan: @plan, status: 'active')
    login_as(@account)

    get checkout_success_path

    assert_response :success
    assert_template 'checkout/success'
    assert_select 'h1', text: /Subscription confirmed/
    assert_select 'strong', text: @plan.name
  end

  test 'success redirects if no active subscription' do
    login_as(@account)

    get checkout_success_path

    assert_redirected_to plan_account_path
    assert_equal 'No active subscription found.', flash[:alert]
  end
end
