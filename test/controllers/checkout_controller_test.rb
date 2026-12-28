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
