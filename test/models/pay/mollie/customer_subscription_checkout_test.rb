require "test_helper"

# Pay::Mollie::Customer#checkout(mode: :subscription) and #complete_subscription_checkout
# ([pay-mollie] 7)
class Pay::Mollie::CustomerSubscriptionCheckoutTest < ActiveSupport::TestCase
  include MollieCheckoutTestHelpers

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
  end

  # == checkout(mode: :subscription)

  test "checkout creates a card first payment for the first period and patches the redirect url" do
    stub_mollie(:post, "payments", fixture: :payment_open)
    update = stub_mollie(:patch, "payments/tr_7UhSN1zuXS", body: {
      redirectUrl: "https://example.com/checkout/return?mollie_payment_id=tr_7UhSN1zuXS",
      cancelUrl: "https://example.com/pricing?mollie_payment_id=tr_7UhSN1zuXS"
    }, fixture: :payment_open)

    checkout = @pay_customer.checkout(mode: :subscription, plan: "basic_monthly", quantity: 3, name: "team",
      redirect_url: "https://example.com/checkout/return", cancel_url: "https://example.com/pricing", locale: "nl_NL")

    assert_instance_of Pay::Mollie::Checkout, checkout
    assert_equal "tr_7UhSN1zuXS", checkout.id
    assert_equal "https://www.mollie.com/checkout/select-method/7UhSN1zuXS", checkout.url
    assert_requested(:post, "#{MOLLIE_API}/payments", times: 1) do |request|
      body = JSON.parse(request.body)
      assert_equal "cst_8wmqcHMN4U", body["customerId"]
      assert_equal "first", body["sequenceType"]
      assert_equal "creditcard", body["method"]
      assert_equal({"value" => "59.97", "currency" => "EUR"}, body["amount"])
      assert_equal "Basic (monthly)", body["description"]
      assert_equal "https://example.com/checkout/return", body["redirectUrl"]
      assert_equal "https://example.com/pricing", body["cancelUrl"]
      assert_equal "nl_NL", body["locale"]
      assert_equal({"pay_checkout" => "subscription", "pay_name" => "team", "pay_plan" => "basic_monthly", "pay_quantity" => 3}, body["metadata"])
      assert_mollie_webhook_url(request)
    end
    assert_requested update
  end

  test "checkout defaults to mode subscription, quantity 1, the default name and the root url" do
    stub_mollie(:post, "payments", fixture: :payment_open)
    update = stub_mollie(:patch, "payments/tr_7UhSN1zuXS",
      body: {redirectUrl: "https://example.com/?mollie_payment_id=tr_7UhSN1zuXS"}, fixture: :payment_open)

    @pay_customer.checkout(plan: "basic_yearly")

    assert_requested(:post, "#{MOLLIE_API}/payments") do |request|
      body = JSON.parse(request.body)
      assert_equal({"value" => "199.00", "currency" => "EUR"}, body["amount"])
      assert_equal({"pay_checkout" => "subscription", "pay_name" => "default", "pay_plan" => "basic_yearly", "pay_quantity" => 1}, body["metadata"])
      refute body.key?("cancelUrl")
      refute body.key?("locale")
    end
    assert_requested update
  end

  test "checkout passes another payment method through" do
    stub_mollie(:post, "payments", body: {method: "paypal"}, fixture: :payment_open)
    stub_mollie(:patch, "payments/tr_7UhSN1zuXS", fixture: :payment_open)

    @pay_customer.checkout(plan: "basic_monthly", method: "paypal")

    assert_requested(:post, "#{MOLLIE_API}/payments", times: 1)
  end

  test "checkout creates the Mollie customer first when needed" do
    pay_customer = create_mollie_customer(processor_id: nil)
    @pay_customer.update!(processor_id: "cst_someone_else")
    created = stub_mollie(:post, "customers", fixture: :customer)
    stub_mollie(:post, "payments", body: {customerId: "cst_8wmqcHMN4U"}, fixture: :payment_open)
    stub_mollie(:patch, "payments/tr_7UhSN1zuXS", fixture: :payment_open)

    checkout = pay_customer.checkout(plan: "basic_monthly")

    assert_requested created
    assert_equal "cst_8wmqcHMN4U", pay_customer.reload.processor_id
    assert_equal "https://www.mollie.com/checkout/select-method/7UhSN1zuXS", checkout.url
  end

  test "checkout checks the plan before calling Mollie" do
    assert_raises(Pay::Mollie::Error) { @pay_customer.checkout(plan: "unknown") }
    assert_raises(Pay::Mollie::Error) { @pay_customer.checkout(plan: "basic_monthly", quantity: 0) }
    assert_raises(ArgumentError) { @pay_customer.checkout(mode: :subscription) }
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "checkout wraps Mollie's refusal" do
    stub_mollie_error(:post, "payments", status: 422, title: "Unprocessable Entity", detail: "The webhook URL is invalid", field: "webhookUrl")

    error = assert_raises(Pay::Mollie::Error) { @pay_customer.checkout(plan: "basic_monthly") }

    assert_equal "webhookUrl", error.field
  end

  test "checkout creates a first payment in Mollie test mode" do
    with_mollie_cassette("checkout/subscription_first_payment") do
      user = User.create!(email: "checkout-subscription@example.com", name: "Checkout Subscription")
      pay_customer = user.set_payment_processor(:mollie)

      checkout = pay_customer.checkout(mode: :subscription, plan: "basic_monthly", quantity: 2,
        redirect_url: "https://example.com/checkout/return", locale: "en_US")

      payment = ::Mollie::Payment.get(checkout.id)
      assert_match %r{\Ahttps://www\.mollie\.com/}, checkout.url
      assert_equal pay_customer.processor_id, payment.customer_id
      assert_equal "first", payment.sequence_type
      assert_equal 39_98, Pay::Mollie::Amount.to_subunits(payment.amount)
      assert_equal "EUR", payment.amount.currency
      assert_equal "subscription", payment.metadata.pay_checkout
      assert_equal "basic_monthly", payment.metadata.pay_plan
      assert_equal 2, payment.metadata.pay_quantity
      assert_equal Pay::Mollie.webhook_url, payment.webhook_url
      assert_equal "https://example.com/checkout/return?mollie_payment_id=#{checkout.id}", payment.redirect_url
    end
  end

  # == complete_subscription_checkout

  test "complete_subscription_checkout creates the subscription one interval after the payment on its mandate" do
    stub_complete_subscription_checkout
    payment = mollie_object(::Mollie::Payment, :payment)

    subscription = travel_to(Time.zone.parse("2026-12-12 10:05")) { Pay::Mollie.complete_checkout(payment) }

    body = created_subscription_body
    assert_equal "2027-01-12", body["startDate"]
    assert_equal "mdt_h3gAaD5zP", body["mandateId"]
    assert_equal({"value" => "19.99", "currency" => "EUR"}, body["amount"])
    assert_equal "1 month", body["interval"]
    assert_equal({"pay_first_payment_id" => "tr_7UhSN1zuXS", "pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => 1}, body["metadata"])
    assert_requested(:post, SUBSCRIPTIONS_URL) { |request| assert_mollie_webhook_url(request) }

    assert_instance_of Pay::Mollie::Subscription, subscription
    assert_equal "sub_rVKGtNd6s3", subscription.processor_id
    assert_equal "default", subscription.name
    assert_equal "basic_monthly", subscription.processor_plan
    assert subscription.active?
    assert_equal "tr_7UhSN1zuXS", subscription.reload.data["mollie_first_payment_id"]
    assert_equal Time.zone.parse("2027-01-12"), subscription.current_period_end
    assert_equal Time.zone.parse("2026-12-12"), subscription.current_period_start

    payment_method = @pay_customer.payment_methods.sole
    assert_equal "mdt_h3gAaD5zP", payment_method.processor_id
    assert payment_method.default?
  end

  test "complete_subscription_checkout adopts a Mollie subscription an earlier, rolled back completion created" do
    stub_complete_subscription_checkout
    orphan = mollie_json(:subscription, metadata: {pay_first_payment_id: "tr_7UhSN1zuXS", pay_name: "default", pay_plan: "basic_monthly", pay_quantity: 1})
    orphan["metadata"].delete("pay_subscription_id")
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"},
      response: {"count" => 1, "_embedded" => {"subscriptions" => [orphan]}, "_links" => {}})
    stub_request(:patch, "#{SUBSCRIPTIONS_URL}/sub_rVKGtNd6s3").to_return do |request|
      body = orphan.merge("metadata" => JSON.parse(request.body)["metadata"])
      {status: 200, body: body.to_json, headers: {"Content-Type" => "application/hal+json"}}
    end

    subscription = Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment))

    assert_not_requested(:post, SUBSCRIPTIONS_URL)
    assert_equal "sub_rVKGtNd6s3", subscription.processor_id
    assert_equal "tr_7UhSN1zuXS", subscription.reload.data["mollie_first_payment_id"]
    assert_requested(:patch, "#{SUBSCRIPTIONS_URL}/sub_rVKGtNd6s3") do |request|
      metadata = JSON.parse(request.body)["metadata"]
      assert_equal subscription.id, metadata["pay_subscription_id"]
      assert_equal "tr_7UhSN1zuXS", metadata["pay_first_payment_id"]
    end
    assert_equal subscription, Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment))
    assert_equal 1, @pay_customer.subscriptions.count
  end

  test "complete_subscription_checkout records the first payment as a charge on the subscription" do
    stub_complete_subscription_checkout
    payment = mollie_object(::Mollie::Payment, :payment)

    subscription = Pay::Mollie.complete_checkout(payment)

    charge = @pay_customer.charges.sole
    assert_equal "tr_7UhSN1zuXS", charge.processor_id
    assert_equal 19_99, charge.amount
    assert_equal subscription, charge.subscription
  end

  test "complete_subscription_checkout links a charge the webhook already created" do
    stub_complete_subscription_checkout
    payment = mollie_object(::Mollie::Payment, :payment)
    charge = Pay::Mollie::Charge.sync(payment.id, object: payment)
    assert_nil charge.subscription

    subscription = Pay::Mollie.complete_checkout(payment)

    assert_equal subscription, charge.reload.subscription
    assert_equal 1, @pay_customer.charges.count
  end

  test "complete_subscription_checkout twice creates one subscription and returns it both times" do
    stub_complete_subscription_checkout
    payment = mollie_object(::Mollie::Payment, :payment)

    first = Pay::Mollie.complete_checkout(payment)
    second = Pay::Mollie.complete_checkout(payment)

    assert_equal first, second
    assert_requested(:post, SUBSCRIPTIONS_URL, times: 1)
    assert_equal 1, @pay_customer.subscriptions.count
    assert_equal 1, @pay_customer.charges.count
    assert_equal first, @pay_customer.charges.sole.subscription
  end

  test "complete_subscription_checkout makes a new subscription for another first payment" do
    stub_complete_subscription_checkout
    first = Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment))
    first.update!(processor_id: "sub_earlier")

    second = Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment, id: "tr_SeconD01"))

    refute_equal first, second
    assert_equal "tr_SeconD01", second.data["mollie_first_payment_id"]
    assert_requested(:post, SUBSCRIPTIONS_URL, times: 2)
  end

  test "complete_subscription_checkout charges the payment's mandate, not an older default" do
    stub_complete_subscription_checkout
    @pay_customer.payment_methods.create!(processor_id: "mdt_0lderCard", default: true)
    @pay_customer.update!(mollie_default_mandate_id: "mdt_0lderCard")

    Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment))

    assert_equal "mdt_h3gAaD5zP", created_subscription_body["mandateId"]
  end

  test "complete_subscription_checkout uses the plan, quantity and name from the payment's metadata" do
    stub_complete_subscription_checkout
    payment = mollie_object(::Mollie::Payment, :payment, amount: {value: "398.00"},
      metadata: {pay_name: "team", pay_plan: "basic_yearly", pay_quantity: "2"})

    subscription = travel_to(Time.zone.parse("2026-12-12 10:05")) { Pay::Mollie.complete_checkout(payment) }

    body = created_subscription_body
    assert_equal({"value" => "398.00", "currency" => "EUR"}, body["amount"])
    assert_equal "12 months", body["interval"]
    assert_equal "2027-12-12", body["startDate"]
    assert_equal "Basic (yearly) (team)", body["description"]
    assert_equal "team", subscription.name
    assert_equal 2, subscription.quantity
  end

  test "complete_subscription_checkout counts the interval from the day the payment was paid" do
    stub_complete_subscription_checkout
    payment = mollie_object(::Mollie::Payment, :payment) # paid 2026-12-12

    travel_to(Time.zone.parse("2026-12-13 08:00")) { Pay::Mollie.complete_checkout(payment) }

    assert_equal "2027-01-12", created_subscription_body["startDate"]
  end

  test "complete_subscription_checkout never starts the subscription in the past" do
    stub_complete_subscription_checkout
    payment = mollie_object(::Mollie::Payment, :payment, metadata: {pay_plan: "daily"}, amount: {value: "1.00"})

    travel_to(Time.zone.parse("2026-12-20 08:00")) { Pay::Mollie.complete_checkout(payment) }

    assert_equal "2026-12-20", created_subscription_body["startDate"]
  end

  test "complete_subscription_checkout does nothing for an unpaid payment" do
    assert_nil @pay_customer.complete_subscription_checkout(mollie_object(::Mollie::Payment, :payment_open))
    assert_not_requested(:any, /api\.mollie\.com/)
    assert_equal 0, Pay::Subscription.count
  end

  test "complete_subscription_checkout refuses another customer's payment" do
    other = create_mollie_customer(processor_id: "cst_0therCust")

    assert_raises(ArgumentError) { other.complete_subscription_checkout(mollie_object(::Mollie::Payment, :payment)) }
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "complete_subscription_checkout creates nothing locally when Mollie refuses the subscription" do
    stub_complete_subscription_checkout
    stub_mollie_error(:post, "customers/cst_8wmqcHMN4U/subscriptions", status: 422, detail: "The mandate is invalid", field: "mandateId")

    assert_raises(Pay::Mollie::Error) { Pay::Mollie.complete_checkout(mollie_object(::Mollie::Payment, :payment)) }

    assert_equal 0, Pay::Subscription.count
    assert_equal 0, @pay_customer.charges.count
  end

  test "subscription_for_first_payment finds only this customer's subscription for the payment" do
    subscription = @pay_customer.subscriptions.create!(processor_id: "sub_a", name: "default", processor_plan: "basic_monthly",
      status: "active", data: {"mollie_first_payment_id" => "tr_7UhSN1zuXS"})
    @pay_customer.subscriptions.create!(processor_id: "sub_b", name: "default", processor_plan: "basic_monthly", status: "active")
    other = create_mollie_customer(processor_id: "cst_0therCust")
    other.subscriptions.create!(processor_id: "sub_c", name: "default", processor_plan: "basic_monthly",
      status: "active", data: {"mollie_first_payment_id" => "tr_0ther"})

    assert_equal subscription, @pay_customer.subscription_for_first_payment("tr_7UhSN1zuXS")
    assert_nil @pay_customer.subscription_for_first_payment("tr_0ther")
    assert_nil @pay_customer.subscription_for_first_payment(nil)
  end
end

# The webhook and the customer's return completing the same checkout at the same time. Threads
# need committed data, so this class doesn't wrap tests in a transaction and cleans up itself.
class Pay::Mollie::CustomerSubscriptionCheckoutConcurrencyTest < ActiveSupport::TestCase
  include MollieCheckoutTestHelpers

  self.use_transactional_tests = false

  teardown do
    [Pay::Charge, Pay::Subscription, Pay::PaymentMethod, Pay::Customer, User].each(&:delete_all)
  end

  test "complete_checkout from two threads at once creates one Mollie subscription" do
    # SQLite has no row locks (`lock!` is a no-op); Rails 8 serializes writers by starting every
    # transaction with BEGIN IMMEDIATE, Rails 7.2 starts deferred transactions, so there the second
    # thread fails with SQLite3::BusyException instead of waiting. PostgreSQL and MySQL lock the row.
    if ActiveRecord::Base.connection.adapter_name.match?(/sqlite/i) && ActiveRecord.version < Gem::Version.new("8.0")
      skip "SQLite transactions on Rails < 8 are deferred, so with_lock doesn't make threads wait"
    end

    pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
    stub_complete_subscription_checkout(delay: 0.3)
    payment = mollie_object(::Mollie::Payment, :payment)

    results = 2.times.map {
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { Pay::Mollie.complete_checkout(payment) }
      end
    }.map(&:value)

    assert_requested(:post, SUBSCRIPTIONS_URL, times: 1)
    assert_equal 1, pay_customer.subscriptions.count
    assert_equal [pay_customer.subscriptions.sole] * 2, results
    assert_equal 1, pay_customer.charges.count
    assert_equal results.first, pay_customer.charges.sole.subscription
  end
end
