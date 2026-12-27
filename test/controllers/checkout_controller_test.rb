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
    create(:subscription, account: @account, plan: @plan, status: 'incomplete', stripe_subscription_id: 'sub_pending')
    Stripe::Subscription.expects(:create).never
    Stripe::Subscription.expects(:retrieve).with(id: 'sub_pending', expand: ['latest_invoice.confirmation_secret']).returns(
      Stripe::Subscription.construct_from(status: 'incomplete', latest_invoice: { confirmation_secret: { client_secret: 'pi_retry' } })
    )

    post create_checkout_path(@plan), params: { payment_method_id: 'pm_retry' }, as: :json
    assert_response :success
    assert_equal 'pi_retry', response.parsed_body['client_secret']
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
