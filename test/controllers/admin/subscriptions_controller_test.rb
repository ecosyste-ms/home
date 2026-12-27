require 'test_helper'

class Admin::SubscriptionsControllerTest < ActionDispatch::IntegrationTest
  def setup
    login_as(create(:account, admin: true))
  end

  test 'active subscriptions link to their details and exclude trials' do
    active = create(:subscription, stripe_subscription_id: 'sub_example', current_period_end: nil)
    trial = create(:subscription, plan: active.plan, status: 'trialing')

    get admin_subscriptions_path(status: 'active')
    assert_response :success
    assert_select 'td', text: active.account.email
    assert_select 'td', text: trial.account.email, count: 0
    assert_select 'a[href=?]', admin_subscription_path(active)

    get admin_subscription_path(active)
    assert_response :success
    assert_select 'a[href=?]', admin_account_path(active.account), text: active.account.email
    assert_select 'a[href=?]', admin_plan_path(active.plan), text: active.plan.name
    assert_select 'dd', text: active.stripe_subscription_id
  end

  test 'plan filter combines with status when there are no matches' do
    trial = create(:subscription, status: 'trialing')
    create(:subscription, plan: create(:plan, :enterprise))

    get admin_subscriptions_path(status: 'active', plan_id: trial.plan_id)
    assert_response :success
    assert_select 'p', text: 'No matching subscriptions.'
  end
end
