require "test_helper"

# Pay.sync(params) and Pay::Mollie.sync_from_params on the checkout return URL ([pay-mollie] 7)
class Pay::Mollie::ReturnSyncTest < ActiveSupport::TestCase
  include MollieCheckoutTestHelpers

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
  end

  test "Pay.sync completes a paid subscription checkout and returns the subscription" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment, query: PAYMENT_WITH_REFUNDS)
    stub_complete_subscription_checkout

    subscription = Pay.sync(ActionController::Parameters.new(mollie_payment_id: "tr_7UhSN1zuXS"))

    assert_instance_of Pay::Mollie::Subscription, subscription
    assert subscription.active?
    assert_equal @pay_customer, subscription.customer
    assert_equal subscription, @pay_customer.charges.sole.subscription
  end

  test "Pay.sync returns the same subscription when the webhook completed the checkout first" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment, query: PAYMENT_WITH_REFUNDS)
    stub_complete_subscription_checkout
    from_webhook = Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment))

    assert_equal from_webhook, Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")
    assert_requested(:post, SUBSCRIPTIONS_URL, times: 1)
  end

  test "Pay.sync returns the Mollie payment while it is open or pending" do
    %w[open pending].each do |status|
      stub_mollie(:get, "payments/tr_7UhSN1zuXS", response: mollie_json(:payment_open, status: status), query: PAYMENT_WITH_REFUNDS)

      result = Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")

      assert_instance_of ::Mollie::Payment, result
      assert_equal status, result.status
    end
    assert_equal 0, Pay::Subscription.count
  end

  test "Pay.sync returns the Mollie payment when it failed, was canceled or expired" do
    %w[failed canceled expired].each do |status|
      stub_mollie(:get, "payments/tr_7UhSN1zuXS", response: mollie_json(:payment_open, status: status), query: PAYMENT_WITH_REFUNDS)

      result = Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")

      assert_instance_of ::Mollie::Payment, result
      assert_equal status, result.status
    end
    assert_equal 0, Pay::Subscription.count
    assert_equal 0, Pay::Charge.count
  end

  test "Pay.sync hands a paid setup checkout to complete_checkout without assuming a subscription" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", response: mollie_json(:payment, amount: {value: "0.00"}, metadata: {pay_checkout: "setup"}), query: PAYMENT_WITH_REFUNDS)
    payment_method = @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", default: true)

    result = Pay::Mollie.stub(:complete_checkout, ->(payment) { payment_method if payment.metadata.pay_checkout == "setup" }) do
      Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")
    end

    assert_equal payment_method, result
  end

  test "Pay.sync returns the charge of a paid payment that isn't a checkout" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", response: mollie_json(:payment).merge("metadata" => nil), query: PAYMENT_WITH_REFUNDS)

    result = Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")

    assert_instance_of Pay::Mollie::Charge, result
    assert_equal 0, Pay::Subscription.count
  end

  test "Pay.sync accepts string keys" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment_open, query: PAYMENT_WITH_REFUNDS)

    assert_instance_of ::Mollie::Payment, Pay.sync("mollie_payment_id" => "tr_7UhSN1zuXS")
  end

  test "Pay.sync ignores a payment whose customer isn't a Pay customer" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", response: mollie_json(:payment, customerId: "cst_unknown"), query: PAYMENT_WITH_REFUNDS)

    assert_nil Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")
    assert_not_requested(:any, /api\.mollie\.com.*(subscriptions|mandates)/)
    assert_equal 0, Pay::Subscription.count
    assert_equal 0, Pay::Charge.count
  end

  test "Pay.sync ignores a payment without a customer" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", response: mollie_json(:payment).except("customerId", "mandateId"), query: PAYMENT_WITH_REFUNDS)

    assert_nil Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")
    assert_equal 0, Pay::Charge.count
  end

  test "a tampered payment id of another customer only ever touches that customer" do
    other = create_mollie_customer(processor_id: "cst_0therCust")
    other_payment = mollie_json(:payment, id: "tr_0therPay", customerId: "cst_0therCust", mandateId: "mdt_0ther")
    stub_mollie(:get, "payments/tr_0therPay", response: other_payment, query: PAYMENT_WITH_REFUNDS)
    stub_mollie(:get, "customers/cst_0therCust/mandates/mdt_0ther", response: mollie_json(:mandate, id: "mdt_0ther"))
    stub_mollie(:get, "customers/cst_0therCust/subscriptions", query: {limit: "250"}, response: {"count" => 0, "_embedded" => {"subscriptions" => []}, "_links" => {}})
    created = mollie_json(:subscription, id: "sub_0ther", customerId: "cst_0therCust", mandateId: "mdt_0ther")
    stub_mollie(:post, "customers/cst_0therCust/subscriptions", response: created)
    stub_mollie(:patch, "customers/cst_0therCust/subscriptions/sub_0ther", response: created)

    # The current user (@pay_customer) returns with someone else's payment id
    result = Pay.sync(mollie_payment_id: "tr_0therPay")

    assert_equal other, result.customer
    assert_equal 0, @pay_customer.subscriptions.count
    assert_equal 0, @pay_customer.charges.count
    assert_equal 0, @pay_customer.payment_methods.count
    assert_not_requested(:any, /cst_8wmqcHMN4U/)
  end

  test "Pay.sync ignores malformed payment ids without calling Mollie" do
    ["", "../customers/cst_8wmqcHMN4U", "sub_rVKGtNd6s3", "tr_x?embed=y", ["tr_7UhSN1zuXS"]].each do |id|
      assert_nil Pay.sync(mollie_payment_id: id), "expected #{id.inspect} to be ignored"
    end
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "Pay.sync returns nil for a payment Mollie doesn't know" do
    stub_mollie_error(:get, "payments/tr_g0ne", status: 404, title: "Not Found", detail: "No payment exists with token tr_g0ne.", query: PAYMENT_WITH_REFUNDS)

    assert_nil Pay.sync(mollie_payment_id: "tr_g0ne")
  end

  test "Pay.sync raises Pay::Mollie::Error when Mollie fails" do
    stub_mollie_error(:get, "payments/tr_7UhSN1zuXS", status: 500, title: "Internal Server Error", query: PAYMENT_WITH_REFUNDS)

    assert_raises(Pay::Mollie::Error) { Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS") }
  end

  test "Pay.sync still runs Pay's own handlers for other processors' keys" do
    result = Pay::Stripe.stub(:sync_checkout_session, ->(id) { [:stripe, id] }) do
      Pay.sync(ActionController::Parameters.new(session_id: "cs_test_123"))
    end
    assert_equal [:stripe, "cs_test_123"], result

    result = Pay::LemonSqueezy.stub(:sync_order, ->(id) { [:lemon_squeezy, id] }) do
      Pay.sync(lemon_squeezy_order_id: "42")
    end
    assert_equal [:lemon_squeezy, "42"], result

    assert_nil Pay.sync({})
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "sync_from_params can be called directly" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment_open, query: PAYMENT_WITH_REFUNDS)

    assert_equal "open", Pay::Mollie.sync_from_params(ActionController::Parameters.new(mollie_payment_id: "tr_7UhSN1zuXS")).status
    assert_nil Pay::Mollie.sync_from_params({})
  end
end
