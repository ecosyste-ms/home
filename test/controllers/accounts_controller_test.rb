require 'test_helper'

class AccountsControllerTest < ActionDispatch::IntegrationTest
  def setup
    @plan = create(:plan)
    @account = create(:account)
    @subscription = @account.subscriptions.create!(
      plan: @plan,
      status: 'active',
      current_period_start: Time.current,
      current_period_end: 1.month.from_now
    )
  end

  test 'renders account overview page' do
    login_as(@account)
    get account_path
    assert_response :success
    assert_template 'accounts/show'
    assert_select 'h1', 'Overview'
  end

  test 'overview page shows account details' do
    login_as(@account)
    get account_path
    assert_response :success
    assert_select 'p', text: /#{Regexp.escape(@account.name)}/
    assert_select 'p', text: /#{Regexp.escape(@account.email)}/
  end

  test 'overview page shows plan information' do
    login_as(@account)
    get account_path
    assert_response :success
    assert_select 'h3', 'Pro'
    assert_select 'p', text: /5,000 requests/
    assert_select 'p', text: /\$200/
  end

  test 'renders details page' do
    login_as(@account)
    get details_account_path
    assert_response :success
    assert_template 'accounts/details'
    assert_select 'h1', 'Your details'
    assert_select 'input[name="account[name]"]'
    assert_select 'input[name="account[email]"]'
  end

  test 'annual subscribers see the yearly price and only their paid plan is current' do
    @plan.update!(billing_period: 'year')
    create(:plan, :free)
    login_as(@account)

    [plan_account_path, pricing_path].each do |path|
      get path
      assert_response :success
      assert_select '.pricing-table__card', text: /Pro/ do
        assert_select '.h4', text: '$200 per year'
        assert_select 'button[disabled]', text: 'Your current plan'
      end
      assert_select '.pricing-table__card', text: /Free/ do
        assert_select '.h4', text: '$0'
        assert_select '*', text: 'Your current plan', count: 0
        assert_select 'p', text: 'Contact us to downgrade'
      end
    end

    get account_path
    assert_select 'p', text: /per hour at \$200 per year/
  end

  test 'accounts without a subscription see only the default Free plan as current' do
    create(:plan, :free, name: 'Community')
    create(:plan, :free)
    login_as(create(:account))
    [plan_account_path, pricing_path].each do |path|
      get path
      assert_response :success
      assert_select '.pricing-table__card', text: /Free/ do
        assert_select 'button[disabled]', text: 'Your current plan'
      end
      assert_select '.pricing-table__card', text: /Community/ do
        assert_select 'button[disabled]', count: 0
      end
      assert_select '.pricing-table__card p', text: /downgrade/, count: 0
    end
  end

  test 'a missing period end distinguishes renewals from scheduled cancellations' do
    login_as(@account)
    @subscription.update!(current_period_end: nil)
    get account_path
    assert_select 'p', text: 'Next payment date unavailable.'

    @subscription.update!(cancel_at_period_end: true)
    [account_path, plan_account_path, billing_account_path].each do |path|
      get path
      assert_response :success
      assert_select 'p', text: 'Subscription ends at the end of this billing period.'
      assert_select 'p', text: /Next payment/, count: 0
    end
  end

  test 'scheduled cancellation replaces the next payment with the subscription end date' do
    login_as(@account)
    @subscription.update!(cancel_at_period_end: true, current_period_end: Date.new(2027, 2, 12))
    [account_path, plan_account_path, billing_account_path].each do |path|
      get path
      assert_response :success
      assert_select 'p', text: /Subscription ends\s+Feb 12, 2027/
      assert_select 'p', text: /Next payment due|Next invoice/, count: 0
    end

    @subscription.update!(cancel_at_period_end: false)
    get billing_account_path
    assert_select 'p', text: /Next payment due\s+Feb 12, 2027/
  end

  test 'renders plan page' do
    login_as(@account)
    get plan_account_path
    assert_response :success
    assert_template 'accounts/plan'
    assert_select 'h1', 'Plan'
  end

  test 'renders api key page' do
    login_as(@account)
    get api_key_account_path
    assert_response :success
    assert_select 'h1'
  end

  test 'api key page says how to send the key' do
    login_as(@account)
    get api_key_account_path
    assert_response :success
    assert_select 'code', text: 'X-API-Key'
    assert_select 'code', text: 'apikey', count: 2
  end

  test 'api key page lists a key without a usage label' do
    api_key = @account.api_keys.build(name: 'Listed Key')
    api_key.send(:generate_key)
    api_key.save!

    login_as(@account)
    get api_key_account_path
    assert_response :success
    assert_select 'h2', text: 'Listed Key'
    assert_select 'p', text: /Created/
    assert_select 'p', text: /Never used|Last used/, count: 0
  end

  test 'api key page shows empty state' do
    login_as(@account)
    get api_key_account_path
    assert_response :success
    assert_select 'p', text: /don't have any API keys yet/
  end

  test 'api key page warns about a key that does not match its gateway consumer' do
    api_key = @account.api_keys.build(name: 'Broken Key', apisix_consumer_id: 'otherpfx')
    api_key.send(:generate_key)
    api_key.save!

    login_as(@account)
    get api_key_account_path
    assert_response :success
    assert_select '.alert-warning', text: /Revoke it and create a new one/
  end

  test 'api key page shows no warning for a key that matches its gateway consumer' do
    api_key = @account.api_keys.build(name: 'Working Key')
    api_key.send(:generate_key)
    api_key.save!
    api_key.update!(apisix_consumer_id: api_key.key_prefix)

    login_as(@account)
    get api_key_account_path
    assert_response :success
    assert_select '.alert-warning', count: 0
  end

  test 'renders billing page' do
    login_as(@account)
    get billing_account_path
    assert_response :success
    assert_template 'accounts/billing'
    assert_select 'h1', 'Billing'
    assert_select 'h2.h4', 'Payment method'
  end

  test 'billing keeps the payment link available before an invoice has a due date' do
    login_as(@account)
    @account.update!(collection_method: 'send_invoice')
    invoice = create(:invoice, account: @account, status: 'open', due_date: nil,
                      amount_due_cents: 1250, hosted_invoice_url: 'https://example.com/invoice')

    get billing_account_path
    assert_response :success
    assert_select 'p', text: /Invoice due/, count: 0
    assert_select 'p', text: /Amount: \$12\.50/
    assert_select 'a[href=?]', invoice.hosted_invoice_url, text: 'Pay Invoice'

    invoice.update!(due_date: Date.new(2027, 1, 15))
    get billing_account_path
    assert_response :success
    assert_select 'p', text: /Invoice due: Jan 15, 2027/
  end

  test 'billing shows a draft invoice without a payment link when no hosted URL is available' do
    login_as(@account)
    @account.update!(collection_method: 'send_invoice')
    create(:invoice, account: @account, status: 'draft', due_date: nil, hosted_invoice_url: nil)

    get billing_account_path
    assert_response :success
    assert_select '.alert-info', text: /Status: Draft/
    assert_select 'a', text: 'Pay Invoice', count: 0
  end

  test 'billing page shows empty billing history' do
    login_as(@account)
    get billing_account_path
    assert_response :success
    assert_select 'p', text: /No billing history yet/
  end

  test 'renders security page' do
    login_as(@account)
    get security_account_path
    assert_response :success
    assert_template 'accounts/security'
    assert_select 'h1', 'Password and security'
    assert_select 'h2', text: /Linked accounts|Manage connected accounts|Your connected account/
  end

  test 'security page shows connect buttons when no identities' do
    login_as(@account)
    get security_account_path
    assert_response :success
    assert_select 'button', text: /Connect GitHub/
  end

  test 'updates payment method' do
    login_as(@account)
    @account.update(stripe_customer_id: 'cus_123')

    stripe_service = mock('stripe_service')
    stripe_service.expects(:update_payment_method).with('pm_123')

    StripeService.expects(:new).with(@account).returns(stripe_service)

    post update_payment_method_account_path, params: { payment_method_id: 'pm_123' }, as: :json

    assert_response :success
    json = JSON.parse(response.body)
    assert json['success']
  end

  test 'handles payment method update errors' do
    login_as(@account)
    @account.update(stripe_customer_id: 'cus_123')

    stripe_service = mock('stripe_service')
    stripe_service.expects(:update_payment_method).raises(StripeService::StripeError.new('Card declined'))

    StripeService.expects(:new).with(@account).returns(stripe_service)

    post update_payment_method_account_path, params: { payment_method_id: 'pm_123' }, as: :json

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal 'Card declined', json['error']
  end

  test 'all pages include navigation' do
    login_as(@account)
    pages = [
      account_path,
      details_account_path,
      plan_account_path,
      api_key_account_path,
      billing_account_path,
      security_account_path
    ]

    pages.each do |page|
      get page
      assert_response :success
      assert_select 'ul.dboard-nav'
      assert_select 'a', text: 'Overview'
      assert_select 'a', text: 'Your details'
      assert_select 'a', text: 'Plan'
      assert_select 'a', text: 'API Key'
      assert_select 'a', text: 'Billing'
      assert_select 'a', text: 'Password and security'
    end
  end

  test 'all pages include header with account name' do
    login_as(@account)
    pages = [account_path, details_account_path, plan_account_path]

    pages.each do |page|
      get page
      assert_response :success
      assert_select 'h1.display-1', @account.name
    end
  end

  test 'redirects to login when not authenticated' do
    get account_path
    assert_redirected_to login_path
    assert_equal 'You must be logged in to access this page.', flash[:alert]
  end

  test 'all account pages redirect when not authenticated' do
    pages = [
      account_path,
      details_account_path,
      plan_account_path,
      api_key_account_path,
      billing_account_path,
      security_account_path
    ]

    pages.each do |page|
      get page
      assert_redirected_to login_path
    end
  end

  test 'create_api_key creates API key and syncs to APISIX' do
    login_as(@account)

    service_mock = mock('apisix_service')
    service_mock.expects(:create_consumer).returns('test_consumer_id')
    ApisixStubService.expects(:new).returns(service_mock)

    assert_difference '@account.api_keys.count', 1 do
      post create_api_key_account_path, params: { name: 'My API Key' }
    end

    assert_redirected_to api_key_account_path
    assert_not_nil flash[:new_api_key]
    assert_match(/^[a-zA-Z0-9]{32}$/, flash[:new_api_key])

    api_key = @account.api_keys.last
    assert_equal 'My API Key', api_key.name
    assert_equal 'test_consumer_id', api_key.apisix_consumer_id
  end

  test 'create_api_key shows the user the same key it sends to APISIX' do
    login_as(@account)

    sent = {}
    service_mock = mock('apisix_service')
    service_mock.expects(:create_consumer).with { |**args| sent.merge!(args) }.returns('test_consumer_id')
    ApisixStubService.expects(:new).returns(service_mock)

    post create_api_key_account_path, params: { name: 'My API Key' }

    shown = flash[:new_api_key]
    api_key = @account.api_keys.last
    assert_equal sent[:api_key], shown
    assert_equal sent[:consumer_name], api_key.key_prefix
    assert_equal api_key, ApiKey.authenticate(shown)
  end

  test 'create_api_key auto-generates name if not provided' do
    login_as(@account)

    service_mock = mock('apisix_service')
    service_mock.expects(:create_consumer).returns('test_consumer_id')
    ApisixStubService.expects(:new).returns(service_mock)

    post create_api_key_account_path
    assert_redirected_to api_key_account_path

    api_key = @account.api_keys.last
    assert_match(/API Key \d+/, api_key.name)
  end

  test 'create_api_key fails when APISIX is unreachable' do
    login_as(@account)

    service_mock = mock('apisix_service')
    service_mock.expects(:create_consumer).raises(ApisixStubService::ConnectionError.new('Failed to connect'))
    ApisixStubService.expects(:new).returns(service_mock)

    assert_no_difference '@account.api_keys.count' do
      post create_api_key_account_path, params: { name: 'My API Key' }
    end

    assert_redirected_to api_key_account_path
    assert_match(/Failed to create API key/, flash[:alert])
  end

  test 'create_api_key fails when APISIX returns error' do
    login_as(@account)

    service_mock = mock('apisix_service')
    service_mock.expects(:create_consumer).raises(ApisixStubService::ApiError.new('Internal error'))
    ApisixStubService.expects(:new).returns(service_mock)

    assert_no_difference '@account.api_keys.count' do
      post create_api_key_account_path, params: { name: 'My API Key' }
    end

    assert_redirected_to api_key_account_path
    assert_match(/Failed to create API key/, flash[:alert])
  end

  test 'revoke_api_key revokes key and deletes from APISIX' do
    login_as(@account)

    # Create a valid API key
    api_key = @account.api_keys.build(name: 'Test Key')
    api_key.send(:generate_key)
    api_key.apisix_consumer_id = 'test_prefix'
    api_key.save!

    service_mock = mock('apisix_service')
    service_mock.expects(:delete_consumer).with(consumer_name: 'test_prefix').returns(true)
    ApisixStubService.expects(:new).returns(service_mock)

    delete revoke_api_key_account_path(api_key_id: api_key.id)

    assert_redirected_to api_key_account_path
    assert_match(/API Key has been revoked/, flash[:notice])

    api_key.reload
    assert api_key.revoked?
  end

  test 'revoke_api_key handles keys without APISIX consumer ID' do
    login_as(@account)

    # Create a valid API key without consumer ID
    api_key = @account.api_keys.build(name: 'Test Key')
    api_key.send(:generate_key)
    api_key.save!

    # Should not call APISIX service
    ApisixService.expects(:new).never

    delete revoke_api_key_account_path(api_key_id: api_key.id)

    assert_redirected_to api_key_account_path
    assert_match(/API Key has been revoked/, flash[:notice])

    api_key.reload
    assert api_key.revoked?
  end

  test 'revoke_api_key fails when APISIX delete fails' do
    login_as(@account)

    # Create a valid API key
    api_key = @account.api_keys.build(name: 'Test Key')
    api_key.send(:generate_key)
    api_key.apisix_consumer_id = 'test_prefix'
    api_key.save!

    service_mock = mock('apisix_service')
    service_mock.expects(:delete_consumer).raises(ApisixStubService::ApiError.new('Internal error'))
    ApisixStubService.expects(:new).returns(service_mock)

    delete revoke_api_key_account_path(api_key_id: api_key.id)

    assert_redirected_to api_key_account_path
    assert_match(/Failed to revoke API key/, flash[:alert])

    api_key.reload
    assert_not api_key.revoked?
  end
end
