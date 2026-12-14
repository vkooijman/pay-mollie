require "test_helper"

# Pay::Mollie::Customer#checkout(mode: :setup) and #complete_setup_checkout ([pay-mollie] 8)
class Pay::Mollie::CustomerSetupCheckoutTest < ActiveSupport::TestCase
  include MollieWebhookTestHelpers
  include ActiveJob::TestHelper

  CUSTOMER_ID = "cst_8wmqcHMN4U"
  OLD_MANDATE = "mdt_h3gAaD5zP"
  NEW_MANDATE = "mdt_NewCard01"
  SETUP_PAYMENT = "tr_SetUp00001"
  SUBSCRIPTIONS_URL = "#{MollieTestHelpers::MOLLIE_API}/customers/#{CUSTOMER_ID}/subscriptions".freeze
  ANY_SUBSCRIPTIONS_URL = %r{\A#{SUBSCRIPTIONS_URL}}

  setup do
    @pay_customer = create_mollie_customer(processor_id: CUSTOMER_ID)
  end

  # == checkout(mode: :setup)

  test "checkout(mode: :setup) creates a €0.00 card first payment with setup metadata" do
    stub_mollie(:post, "payments", fixture: :payment_open)
    update = stub_mollie(:patch, "payments/tr_7UhSN1zuXS",
      body: {redirectUrl: "https://example.com/billing?mollie_payment_id=tr_7UhSN1zuXS"}, fixture: :payment_open)

    checkout = @pay_customer.checkout(mode: :setup, redirect_url: "https://example.com/billing", locale: "en_US")

    assert_instance_of Pay::Mollie::Checkout, checkout
    assert_equal "tr_7UhSN1zuXS", checkout.id
    assert_equal "https://www.mollie.com/checkout/select-method/7UhSN1zuXS", checkout.url
    assert_requested(:post, "#{MOLLIE_API}/payments") do |request|
      body = JSON.parse(request.body)
      assert_equal CUSTOMER_ID, body["customerId"]
      assert_equal "first", body["sequenceType"]
      assert_equal "creditcard", body["method"]
      assert_equal({"value" => "0.00", "currency" => "EUR"}, body["amount"])
      assert_equal "Update payment method", body["description"]
      assert_equal({"pay_checkout" => "setup"}, body["metadata"])
      assert_equal "en_US", body["locale"]
      assert_mollie_webhook_url(request)
    end
    assert_requested update
  end

  test "checkout(mode: :setup) takes the currency and description from options" do
    stub_mollie(:post, "payments", body: {amount: {value: "0.00", currency: "USD"}, description: "New card"}, fixture: :payment_open)
    stub_mollie(:patch, "payments/tr_7UhSN1zuXS", fixture: :payment_open)

    checkout = @pay_customer.checkout(mode: :setup, currency: "usd", description: "New card")

    assert_equal "tr_7UhSN1zuXS", checkout.id
  end

  test "checkout(mode: :setup) uses the currency of the customer's renewing subscription" do
    create_subscription(status: "canceled", object: {"amount" => {"value" => "10.00", "currency" => "GBP"}}, created_at: 1.minute.ago)
    create_subscription(status: "past_due", object: {"amount" => {"value" => "19.99", "currency" => "USD"}}, created_at: 1.day.ago)

    assert_equal "USD", @pay_customer.send(:setup_checkout_currency)
  end

  test "checkout(mode: :setup) falls back to the plan's currency, then EUR" do
    assert_equal "EUR", @pay_customer.send(:setup_checkout_currency), "no subscriptions"

    subscription = create_subscription(status: "active", object: nil, processor_plan: "chf_monthly")
    original = Pay::Mollie.plan_resolver
    Pay::Mollie.plan_resolver = ->(plan) { (plan == "chf_monthly") ? {amount: 10_00, currency: "CHF", interval: "1 month", description: "CHF"} : nil }
    assert_equal "CHF", @pay_customer.send(:setup_checkout_currency)

    subscription.update!(processor_plan: "unknown")
    assert_equal "EUR", @pay_customer.send(:setup_checkout_currency), "a plan the resolver doesn't know"
  ensure
    Pay::Mollie.plan_resolver = original
  end

  test "checkout(mode: :setup) creates a €0.00 card first payment in Mollie test mode" do
    with_mollie_cassette("checkout/setup") do
      user = User.create!(email: "setup-checkout@example.com", name: "Sam Setup")
      pay_customer = user.set_payment_processor(:mollie)

      checkout = pay_customer.checkout(mode: :setup, redirect_url: "https://example.com/billing", locale: "en_US")

      assert_match(/\Atr_/, checkout.id)
      assert_match(%r{\Ahttps://www\.mollie\.com/}, checkout.url)
      payment = ::Mollie::Payment.get(checkout.id)
      assert_equal 0, Pay::Mollie::Amount.to_subunits(payment.amount)
      assert_equal "EUR", payment.amount.currency
      assert_equal "first", payment.sequence_type
      assert_equal "creditcard", payment.method
      assert_equal "setup", payment.metadata.pay_checkout
      assert_equal pay_customer.processor_id, payment.customer_id
      assert_equal Pay::Mollie.webhook_url, payment.webhook_url
      assert_equal "https://example.com/billing?mollie_payment_id=#{checkout.id}", payment.redirect_url
    end
  end

  # == complete_setup_checkout

  test "completing a setup checkout makes the new card the default and moves active subscriptions to it" do
    old = create_old_payment_method
    stub_new_mandate
    patches = stub_subscriptions

    payment_method = @pay_customer.complete_setup_checkout(setup_payment)

    assert_instance_of Pay::Mollie::PaymentMethod, payment_method
    assert_equal NEW_MANDATE, payment_method.processor_id
    assert_equal "4242", payment_method.last4
    assert payment_method.default?
    refute old.reload.default?
    assert_equal NEW_MANDATE, @pay_customer.reload.mollie_default_mandate_id
    assert_equal payment_method, @pay_customer.default_payment_method
    assert_equal [{"mandateId" => NEW_MANDATE}], patches
  end

  test "completing a setup checkout twice changes nothing the second time" do
    create_old_payment_method
    stub_new_mandate
    patches = stub_subscriptions

    first = @pay_customer.complete_setup_checkout(setup_payment)
    second = @pay_customer.complete_setup_checkout(setup_payment)

    assert_equal first, second
    assert second.default?
    assert_equal 2, @pay_customer.payment_methods.count
    assert_equal 1, patches.size, "the subscription is moved once"
  end

  test "completing a setup checkout moves the local subscriptions to the new mandate too" do
    create_old_payment_method
    subscription = create_subscription(status: "active", object: nil, processor_id: "sub_rVKGtNd6s3", payment_method_id: OLD_MANDATE)
    stub_new_mandate
    stub_subscriptions

    @pay_customer.complete_setup_checkout(setup_payment)

    assert_equal NEW_MANDATE, subscription.reload.payment_method_id
  end

  test "completing a setup checkout waits for a mandate Mollie hasn't marked valid yet" do
    create_old_payment_method
    mandate = stub_request(:get, "#{MollieTestHelpers::MOLLIE_API}/customers/#{CUSTOMER_ID}/mandates/#{NEW_MANDATE}")
      .to_return(mandate_response(status: "pending"), mandate_response(status: "pending"), mandate_response(status: "valid"))
    patches = stub_subscriptions
    sleeps = 0

    payment_method = with_mandate_wait(5) do
      @pay_customer.stub(:sleep, ->(_seconds) { sleeps += 1 }) { @pay_customer.complete_setup_checkout(setup_payment) }
    end

    assert_requested mandate, times: 3
    assert_equal 2, sleeps
    assert payment_method.default?
    assert_equal [{"mandateId" => NEW_MANDATE}], patches
  end

  test "completing a setup checkout whose mandate stays pending finishes it in a job" do
    old = create_old_payment_method
    stub_new_mandate(status: "pending")
    patches = stub_subscriptions

    result = with_mandate_wait(0) { @pay_customer.complete_setup_checkout(setup_payment) }

    assert_nil result
    assert_enqueued_with job: Pay::Mollie::CompleteSetupCheckoutJob, args: [SETUP_PAYMENT]
    assert_empty patches
    assert old.reload.default?
    assert_equal "pending", @pay_customer.payment_methods.find_by!(processor_id: NEW_MANDATE).mandate_status
    assert_raises(Pay::Mollie::CompleteSetupCheckoutJob::MandatePending) do
      with_mandate_wait(0) { @pay_customer.complete_setup_checkout(setup_payment, defer: false) }
    end
  end

  test "the job retries while the mandate is pending and finishes the checkout once it is valid" do
    create_old_payment_method
    stub_mollie(:get, "payments/#{SETUP_PAYMENT}", response: setup_payment_json)
    stub_request(:get, "#{MollieTestHelpers::MOLLIE_API}/customers/#{CUSTOMER_ID}/mandates/#{NEW_MANDATE}")
      .to_return(mandate_response(status: "pending"), mandate_response(status: "valid"))
    patches = stub_subscriptions

    with_mandate_wait(0) do
      Pay::Mollie::CompleteSetupCheckoutJob.perform_now(SETUP_PAYMENT)
      assert_enqueued_with job: Pay::Mollie::CompleteSetupCheckoutJob, args: [SETUP_PAYMENT]
      assert_empty patches

      perform_enqueued_jobs
    end

    assert_equal NEW_MANDATE, @pay_customer.reload.default_payment_method.processor_id
    assert_equal [{"mandateId" => NEW_MANDATE}], patches
  end

  test "complete_checkout returns the payment method of a paid setup payment" do
    stub_new_mandate
    stub_subscriptions

    payment_method = Pay::Mollie.complete_checkout(setup_payment)

    assert_instance_of Pay::Mollie::PaymentMethod, payment_method
    assert_equal NEW_MANDATE, payment_method.processor_id
  end

  test "completing ignores unpaid payments, payments without a mandate and other customers' payments" do
    assert_nil @pay_customer.complete_setup_checkout(setup_payment(status: "open", paidAt: nil, mandateId: nil))
    assert_nil @pay_customer.complete_setup_checkout(setup_payment(status: "failed", paidAt: nil))
    assert_nil @pay_customer.complete_setup_checkout(setup_payment(mandateId: nil))
    assert_nil @pay_customer.complete_setup_checkout(setup_payment(customerId: "cst_someone_else"))
    assert_equal 0, @pay_customer.payment_methods.count
  end

  test "completing with an invalid mandate returns nil and moves no subscription" do
    stub_new_mandate(status: "invalid")

    assert_nil @pay_customer.complete_setup_checkout(setup_payment)
    assert_equal 0, @pay_customer.payment_methods.count
    assert_not_requested :get, ANY_SUBSCRIPTIONS_URL
  end

  test "a late completion doesn't override a newer card the customer chose since" do
    newer = @pay_customer.payment_methods.create!(processor_id: "mdt_Newer0001", default: true,
      data: {"mandate_status" => "valid", "mandate_created_at" => "2026-12-14T10:00:00Z"})
    @pay_customer.update!(mollie_default_mandate_id: "mdt_Newer0001")
    stub_new_mandate

    payment_method = @pay_customer.complete_setup_checkout(setup_payment)

    assert_equal NEW_MANDATE, payment_method.processor_id
    refute payment_method.default?
    assert newer.reload.default?
    assert_not_requested :get, ANY_SUBSCRIPTIONS_URL
  end

  test "completing raises when Mollie rejects moving a subscription, so the webhook is retried" do
    stub_new_mandate
    stub_mollie(:get, "customers/#{CUSTOMER_ID}/subscriptions", query: {limit: "250"}, fixture: :subscriptions_list)
    stub_mollie_error(:patch, "customers/#{CUSTOMER_ID}/subscriptions/sub_rVKGtNd6s3", status: 500, title: "Internal Server Error")

    assert_raises(Pay::Mollie::Error) { @pay_customer.complete_setup_checkout(setup_payment) }
    assert_nil @pay_customer.reload.mollie_default_mandate_id
  end

  # == The webhook path

  test "a paid €0.00 setup payment's webhook creates no charge, makes the card default and moves subscriptions; repeating it changes nothing" do
    old = create_old_payment_method
    subscription = create_subscription(status: "past_due", processor_id: "sub_rVKGtNd6s3",
      object: mollie_json(:subscription), data: {"mollie_failed_payment_id" => "tr_Failed0001"})
    stub_request(:get, "#{MOLLIE_API}/payments/#{SETUP_PAYMENT}?embed=refunds%2Cchargebacks")
      .to_return(status: 200, body: setup_payment_json.to_json, headers: {"Content-Type" => "application/hal+json"})
    stub_new_mandate
    patches = stub_subscriptions

    2.times { Pay::Mollie::Webhooks::Notification.new.call({"id" => SETUP_PAYMENT}) }

    assert_equal 0, Pay::Charge.count, "a €0.00 payment is not a charge"
    payment_method = @pay_customer.payment_methods.find_by!(processor_id: NEW_MANDATE)
    assert payment_method.default?
    refute old.reload.default?
    assert_equal 2, @pay_customer.payment_methods.count
    assert_equal [{"mandateId" => NEW_MANDATE}], patches, "the active subscription is moved once"
    assert_equal "past_due", subscription.reload.status, "[pay-mollie] 9 resolves past due subscriptions"
  end

  private

  def setup_payment_json(**overrides)
    json = mollie_json(:payment, id: SETUP_PAYMENT, amount: {value: "0.00"}, amountRemaining: {value: "0.00"},
      settlementAmount: {value: "0.00"}, description: "Update payment method", mandateId: NEW_MANDATE,
      details: {cardNumber: "4242", cardLabel: "Visa"}, **overrides)
    json.merge("metadata" => {"pay_checkout" => "setup"})
  end

  def setup_payment(**overrides)
    ::Mollie::Payment.new(::Mollie::Util.nested_underscore_keys(setup_payment_json(**overrides)))
  end

  def create_old_payment_method
    @pay_customer.update!(mollie_default_mandate_id: OLD_MANDATE)
    @pay_customer.payment_methods.create!(processor_id: OLD_MANDATE, default: true, payment_method_type: "card",
      last4: "6787", data: {"mandate_status" => "valid", "mandate_created_at" => "2026-12-12T10:01:30Z"})
  end

  def create_subscription(status:, object:, processor_id: "sub_#{SecureRandom.hex(4)}", processor_plan: "basic_monthly", **attributes)
    @pay_customer.subscriptions.create!(name: "default", processor_id: processor_id, processor_plan: processor_plan,
      status: status, quantity: 1, object: object, **attributes)
  end

  def mandate_response(**overrides)
    body = mollie_json(:mandate, id: NEW_MANDATE, createdAt: "2026-12-14T09:00:00+00:00", signatureDate: "2026-12-14",
      details: {cardNumber: "4242", cardLabel: "Visa", cardExpiryDate: "2031-03-31"}, **overrides)
    {status: 200, body: body.to_json, headers: {"Content-Type" => "application/hal+json"}}
  end

  def with_mandate_wait(seconds)
    previous = Pay::Mollie::CompleteSetupCheckoutJob.mandate_wait
    Pay::Mollie::CompleteSetupCheckoutJob.mandate_wait = seconds
    yield
  ensure
    Pay::Mollie::CompleteSetupCheckoutJob.mandate_wait = previous
  end

  def stub_new_mandate(**overrides)
    stub_mollie(:get, "customers/#{CUSTOMER_ID}/mandates/#{NEW_MANDATE}", response: mollie_json(:mandate, id: NEW_MANDATE,
      createdAt: "2026-12-14T09:00:00+00:00", signatureDate: "2026-12-14",
      details: {cardNumber: "4242", cardLabel: "Visa", cardExpiryDate: "2031-03-31"}, **overrides))
  end

  # Stubs the customer's subscriptions: one active subscription on the old mandate until it is
  # PATCHed, after which Mollie lists it on the new one. Returns the PATCH bodies.
  def stub_subscriptions
    patches = []
    mandate_id = OLD_MANDATE
    hal = {"Content-Type" => "application/hal+json"}

    stub_request(:get, SUBSCRIPTIONS_URL).with(query: {limit: "250"}).to_return do
      list = mollie_json(:subscriptions_list)
      list["_embedded"]["subscriptions"].each { |subscription| subscription["mandateId"] = mandate_id }
      {status: 200, body: list.to_json, headers: hal}
    end
    stub_request(:patch, "#{SUBSCRIPTIONS_URL}/sub_rVKGtNd6s3").to_return do |request|
      body = JSON.parse(request.body)
      patches << body
      mandate_id = body["mandateId"]
      {status: 200, body: mollie_json(:subscription).merge("mandateId" => mandate_id).to_json, headers: hal}
    end
    patches
  end
end
