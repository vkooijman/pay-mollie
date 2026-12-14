require "test_helper"

# The dummy app's demo pages (docs/development.md) render and drive pay-mollie, so they keep
# working for manual testing against Mollie test mode. Mollie's API is stubbed.
class DemoPagesTest < ActionDispatch::IntegrationTest
  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U", email: "demo@example.com")
    @subscription = @pay_customer.subscriptions.create!(
      processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "daily", status: "active",
      current_period_start: Time.current, current_period_end: 1.day.from_now
    )
    @pay_customer.charges.create!(processor_id: "tr_7UhSN1zuXS", amount: 1_00, currency: "EUR", subscription: @subscription)
    @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", payment_method_type: "card", default: true, data: {"brand" => "Visa", "last4" => "4242"})
  end

  test "a POST to the root answers 200, for the Mollie dashboard's URL check" do
    post "/"
    assert_response :success
  end

  test "the pages ask to sign in first" do
    get billing_path
    assert_redirected_to new_session_path
  end

  test "a signed in user sees the plans, billing and activity pages" do
    post session_path, params: {email: "demo@example.com"}

    get root_path
    assert_response :success
    assert_select "form[action='#{checkouts_path}']", DUMMY_PLANS.size

    get billing_path
    assert_response :success
    assert_select "code", text: "sub_rVKGtNd6s3"
    assert_select "code", text: "tr_7UhSN1zuXS"
    assert_select "code", text: "mdt_h3gAaD5zP"
    assert_select "form[action='#{cancel_subscription_path(@subscription)}']"

    get activity_path
    assert_response :success
    assert_select "code", text: /pay\/webhooks\/mollie\?token=…/
  end

  test "subscribing redirects to Mollie's checkout" do
    stub_mollie(:post, "payments", fixture: :payment_open)
    stub_mollie(:patch, "payments/tr_7UhSN1zuXS", fixture: :payment_open)
    post session_path, params: {email: "demo@example.com"}

    post checkouts_path, params: {plan: "daily", quantity: 2}

    assert_redirected_to "https://www.mollie.com/checkout/select-method/7UhSN1zuXS"
    assert_requested(:post, "#{MOLLIE_API}/payments") do |request|
      assert_equal "http://www.example.com/checkout/return", JSON.parse(request.body)["redirectUrl"]
    end
  end

  test "refund amounts take a decimal comma or point" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment, query: PAYMENT_WITH_REFUNDS)
    refunds = stub_mollie(:post, "payments/tr_7UhSN1zuXS/refunds", fixture: :refund)
    post session_path, params: {email: "demo@example.com"}
    charge = @pay_customer.charges.sole

    post refund_charge_path(charge), params: {amount: "0,40"}
    post refund_charge_path(charge), params: {amount: "€ 0.25"}

    bodies = []
    assert_requested(:post, "#{MOLLIE_API}/payments/tr_7UhSN1zuXS/refunds", times: 2) { |request| bodies << JSON.parse(request.body)["amount"]["value"] }
    assert_equal %w[0.40 0.25], bodies
    assert_requested refunds, times: 2
  end

  test "what pay-mollie refuses shows as an alert" do
    post session_path, params: {email: "demo@example.com"}

    post swap_subscription_path(@subscription), params: {plan: "no_such_plan"}

    assert_redirected_to root_path
    assert_match "Pay::Mollie::Error", flash[:alert]
  end
end
