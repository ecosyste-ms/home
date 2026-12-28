require 'test_helper'

class SubscriptionLimitsTest < ActionDispatch::IntegrationTest
  def setup
    @gateway = ApisixStubService.new
    ApisixService.stubs(:for_environment).returns(@gateway)
    @account = create(:account)
    @subscription = create(:subscription, account: @account, stripe_subscription_id: 'sub_limits')
    login_as(@account)
    post create_api_key_account_path
    @consumer = @account.api_keys.sole.apisix_consumer_id
  end

  def gateway_limit
    @gateway.get_consumer(@consumer).dig('value', :plugins, :'limit-count', :count)
  end

  test 'admin cancellation immediately removes paid limits' do
    assert_equal @subscription.plan.requests_per_hour, gateway_limit
    login_as(create(:account, admin: true))
    post cancel_admin_subscription_path(@subscription)
    assert_redirected_to admin_subscription_path(@subscription)
    assert @subscription.reload.canceled?
    assert_equal ENV.fetch('DEFAULT_REQUESTS_PER_HOUR', 300).to_i, gateway_limit
  end

  test 'switching plans updates an existing consumer' do
    plan = create(:plan, :enterprise, stripe_price_id: 'price_enterprise')
    remote = Stripe::Subscription.construct_from(
      id: 'sub_limits', status: 'active', cancel_at_period_end: false,
      items: { data: [{ id: 'si_plan', quantity: 1, current_period_start: nil, current_period_end: nil }] }
    )
    Stripe::Subscription.stubs(:retrieve).returns(remote)
    Stripe::Subscription.stubs(:update).returns(remote)

    StripeService.new(@account).update_subscription(@subscription, plan)
    assert_equal plan.requests_per_hour, gateway_limit
  end
end
