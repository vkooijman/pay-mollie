require "test_helper"

# The shared checkout plumbing; the subscription and setup modes have their own tests.
class Pay::Mollie::CustomerCheckoutTest < ActiveSupport::TestCase
  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
  end

  test "checkout refuses payment mode and unknown modes" do
    assert_raises(Pay::NotSupportedError) { @pay_customer.checkout(mode: :payment, amount: 100) }
    assert_raises(Pay::NotSupportedError) { @pay_customer.checkout(mode: :bogus) }
  end

  test "create_first_payment creates a card first payment and patches the redirect url" do
    stub_mollie(:post, "payments", fixture: :payment_open)
    update = stub_mollie(:patch, "payments/tr_7UhSN1zuXS",
      body: {redirectUrl: "https://example.com/billing/return?tab=1&mollie_payment_id=tr_7UhSN1zuXS"},
      fixture: :payment_open)

    checkout = @pay_customer.send(:create_first_payment, amount: 19_99, currency: "eur", description: "Basic (monthly)",
      metadata: {pay_checkout: "subscription", pay_plan: "basic_monthly"}, redirect_url: "https://example.com/billing/return?tab=1", locale: "nl_NL")

    assert_instance_of Pay::Mollie::Checkout, checkout
    assert_equal "tr_7UhSN1zuXS", checkout.id
    assert_equal "https://www.mollie.com/checkout/select-method/7UhSN1zuXS", checkout.url
    assert_instance_of ::Mollie::Payment, checkout.payment
    assert_requested(:post, "#{MOLLIE_API}/payments") do |request|
      body = JSON.parse(request.body)
      assert_equal "cst_8wmqcHMN4U", body["customerId"]
      assert_equal "first", body["sequenceType"]
      assert_equal "creditcard", body["method"]
      assert_equal({"value" => "19.99", "currency" => "EUR"}, body["amount"])
      assert_equal({"pay_checkout" => "subscription", "pay_plan" => "basic_monthly"}, body["metadata"])
      assert_equal "nl_NL", body["locale"]
      refute body.key?("cancelUrl")
      assert_mollie_webhook_url(request)
    end
    assert_requested update
  end

  test "create_first_payment defaults the redirect url to the root url and patches a cancel url" do
    stub_mollie(:post, "payments", body: {redirectUrl: "https://example.com/"}, fixture: :payment_open)
    update = stub_mollie(:patch, "payments/tr_7UhSN1zuXS", body: {
      redirectUrl: "https://example.com/?mollie_payment_id=tr_7UhSN1zuXS",
      cancelUrl: "https://example.com/pricing?mollie_payment_id=tr_7UhSN1zuXS"
    }, fixture: :payment_open)

    @pay_customer.send(:create_first_payment, amount: 0, currency: "EUR", description: "Update payment method",
      metadata: {pay_checkout: "setup"}, cancel_url: "https://example.com/pricing")

    assert_requested update
  end

  test "create_first_payment creates the Mollie customer first when needed" do
    @pay_customer.update!(processor_id: "cst_someone_else")
    pay_customer = create_mollie_customer(processor_id: nil)
    customer = stub_mollie(:post, "customers", fixture: :customer)
    stub_mollie(:post, "payments", body: {customerId: "cst_8wmqcHMN4U"}, fixture: :payment_open)
    stub_mollie(:patch, "payments/tr_7UhSN1zuXS", fixture: :payment_open)

    pay_customer.send(:create_first_payment, amount: 100, currency: "eur", description: "x", metadata: {pay_checkout: "subscription"})

    assert_requested customer
  end

  test "create_first_payment requires pay_checkout metadata" do
    assert_raises(ArgumentError) do
      @pay_customer.send(:create_first_payment, amount: 100, currency: "eur", description: "x", metadata: {})
    end
  end

  test "create_first_payment wraps Mollie errors" do
    stub_mollie_error(:post, "payments", status: 422, title: "Unprocessable Entity", detail: "The amount is too low", field: "amount")

    error = assert_raises(Pay::Mollie::Error) do
      @pay_customer.send(:create_first_payment, amount: 1, currency: "eur", description: "x", metadata: {pay_checkout: "subscription"})
    end
    assert_equal "amount", error.field
  end

  test "url_with_payment_id keeps the query and replaces an old id" do
    assert_equal "https://example.com/?mollie_payment_id=tr_1", Pay::Mollie.url_with_payment_id("https://example.com/", "tr_1")
    assert_equal "https://example.com/r?a=1&b=x+y&mollie_payment_id=tr_2",
      Pay::Mollie.url_with_payment_id("https://example.com/r?a=1&b=x+y&mollie_payment_id=tr_1", "tr_2")
  end

  test "complete_checkout hands a paid checkout payment to the customer's handler" do
    with_customer_method(:complete_subscription_checkout, ->(payment) { [:subscription, @pay_customer.id, payment.id] }) do
      payment = mollie_object(::Mollie::Payment, :payment)
      assert_equal [:subscription, @pay_customer.id, "tr_7UhSN1zuXS"], Pay::Mollie.complete_checkout(payment)
    end

    with_customer_method(:complete_setup_checkout, ->(_payment) { [:setup, @pay_customer.id] }) do
      payment = mollie_object(::Mollie::Payment, :payment, metadata: {pay_checkout: "setup"})
      assert_equal [:setup, @pay_customer.id], Pay::Mollie.complete_checkout(payment)
    end
  end

  test "complete_checkout ignores unpaid payments, payments without checkout metadata and unknown customers" do
    with_customer_method(:complete_subscription_checkout, ->(_) { flunk "should not complete" }) do
      assert_nil Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment_open))
      assert_nil Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment_recurring))
      assert_nil Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment, customerId: "cst_unknown"))
      assert_nil Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment, metadata: {pay_checkout: "payment"}))
    end
  end

  private

  # Runs the block with the Pay customer that Pay::Mollie.complete_checkout looks up answering
  # `name` through `body`
  def with_customer_method(name, body, &block)
    pay_customer = @pay_customer
    finder = ->(**conditions) { pay_customer if conditions == {processor: "mollie", processor_id: pay_customer.processor_id} }
    Pay::Customer.stub(:find_by, finder) { pay_customer.stub(name, body, &block) }
  end
end
