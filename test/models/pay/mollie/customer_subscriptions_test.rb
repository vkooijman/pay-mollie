require "test_helper"

# Pay::Mollie::Customer#subscribe and #sync_subscriptions ([pay-mollie] 5)
class Pay::Mollie::CustomerSubscriptionsTest < ActiveSupport::TestCase
  SUBSCRIPTIONS_URL = "#{MollieTestHelpers::MOLLIE_API}/customers/cst_8wmqcHMN4U/subscriptions".freeze

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
  end

  # Stubs the calls subscribe makes after finding a mandate: list subscriptions (for a unique
  # description), create the subscription, and add pay_subscription_id to its metadata. The
  # responses echo the plan and quantity like Mollie would.
  def stub_subscribe(quantity: 1, amount: "19.99", list: {"count" => 0, "_embedded" => {"subscriptions" => []}, "_links" => {}})
    metadata = {"pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => quantity}
    created = mollie_json(:subscription, amount: {value: amount}).merge("metadata" => metadata)
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, response: list)
    stub_mollie(:post, "customers/cst_8wmqcHMN4U/subscriptions", response: created)
    stub_request(:patch, "#{SUBSCRIPTIONS_URL}/sub_rVKGtNd6s3").to_return do |request|
      body = created.merge("metadata" => JSON.parse(request.body)["metadata"])
      {status: 200, body: body.to_json, headers: {"Content-Type" => "application/hal+json"}}
    end
  end

  def created_subscription_body
    body = nil
    assert_requested(:post, SUBSCRIPTIONS_URL) { |request| body = JSON.parse(request.body) }
    body
  end

  # == subscribe

  test "subscribe creates a Mollie subscription on the default payment method's mandate" do
    @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", default: true)
    stub_subscribe(quantity: 3, amount: "59.97")

    subscription = travel_to(Time.zone.parse("2026-12-14 09:00")) do
      @pay_customer.subscribe(plan: "basic_monthly", quantity: 3)
    end

    body = created_subscription_body
    assert_equal({"value" => "59.97", "currency" => "EUR"}, body["amount"])
    assert_equal "1 month", body["interval"]
    assert_equal "Basic (monthly) (default)", body["description"]
    assert_equal "mdt_h3gAaD5zP", body["mandateId"]
    assert_equal "2026-12-14", body["startDate"]
    assert_equal({"pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => 3}, body["metadata"])
    assert_requested(:post, SUBSCRIPTIONS_URL) { |request| assert_mollie_webhook_url(request) }

    assert_instance_of Pay::Mollie::Subscription, subscription
    assert subscription.persisted?
    assert_equal "sub_rVKGtNd6s3", subscription.processor_id
    assert_equal "default", subscription.name
    assert_equal "basic_monthly", subscription.processor_plan
    assert_equal 3, subscription.quantity
    assert_equal "active", subscription.status
    assert subscription.active?
    assert @pay_customer.subscribed?(processor_plan: "basic_monthly")
    assert_not_requested(:get, "#{MollieTestHelpers::MOLLIE_API}/customers/cst_8wmqcHMN4U/mandates", query: hash_including({}))
  end

  test "subscribe adds pay_subscription_id to the Mollie subscription's metadata, keeping the other keys" do
    @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", default: true)
    stub_subscribe

    subscription = @pay_customer.subscribe(plan: "basic_monthly")

    expected = {"pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => 1, "pay_subscription_id" => subscription.id}
    assert_requested(:patch, "#{SUBSCRIPTIONS_URL}/sub_rVKGtNd6s3", times: 1) { |request| JSON.parse(request.body) == {"metadata" => expected} }
    assert_equal subscription.id, subscription.metadata["pay_subscription_id"]
    assert_equal subscription.id, subscription.reload.metadata["pay_subscription_id"]
  end

  test "subscribe uses the first valid mandate at Mollie when there is no default payment method" do
    mandates = stub_mollie(:get, "customers/cst_8wmqcHMN4U/mandates", query: {limit: "250"}, fixture: :mandates_list_with_invalid)
    stub_subscribe

    @pay_customer.subscribe(name: "team", plan: "basic_monthly", start_date: Date.new(2027, 1, 12))

    assert_requested mandates
    body = created_subscription_body
    assert_equal "mdt_h3gAaD5zP", body["mandateId"]
    assert_equal "2027-01-12", body["startDate"]
    assert_equal "Basic (monthly) (team)", body["description"]
    assert_equal "team", body["metadata"]["pay_name"]
  end

  test "subscribe makes the description unique when a live subscription already uses it" do
    @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", default: true)
    stub_subscribe(list: mollie_json(:subscriptions_list_with_canceled))

    @pay_customer.subscribe(plan: "basic_monthly")

    assert_match(/\ABasic \(monthly\) \(default\) [A-Za-z0-9]{6}\z/, created_subscription_body["description"])
  end

  test "subscribe without a valid mandate raises an error pointing to checkout" do
    list = mollie_json(:mandates_list_with_invalid)
    list["_embedded"]["mandates"] = list["_embedded"]["mandates"].first(1) # only the invalid one
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/mandates", query: {limit: "250"}, response: list)

    error = assert_raises(Pay::Mollie::Error) { @pay_customer.subscribe(plan: "basic_monthly") }

    assert_equal "Customer has no valid mandate; start the subscription with checkout(mode: :subscription)", error.message
    assert_not_requested(:post, SUBSCRIPTIONS_URL)
    assert_equal 0, Pay::Subscription.count
  end

  test "subscribe for a customer not yet at Mollie raises the mandate error without calling Mollie" do
    pay_customer = create_mollie_customer(processor_id: nil)

    error = assert_raises(Pay::Mollie::Error) { pay_customer.subscribe(plan: "basic_monthly") }

    assert_match "checkout(mode: :subscription)", error.message
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "subscribe checks the plan before calling Mollie" do
    @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", default: true)

    assert_raises(Pay::Mollie::Error) { @pay_customer.subscribe(plan: "unknown_plan") }
    assert_raises(Pay::Mollie::Error) { @pay_customer.subscribe(plan: "basic_monthly", quantity: 0) }
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "subscribe wraps Mollie errors" do
    @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", default: true)
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, response: {"count" => 0, "_embedded" => {"subscriptions" => []}, "_links" => {}})
    stub_mollie_error(:post, "customers/cst_8wmqcHMN4U/subscriptions", status: 422, title: "Unprocessable Entity", detail: "The mandate is invalid", field: "mandateId")

    error = assert_raises(Pay::Mollie::Error) { @pay_customer.subscribe(plan: "basic_monthly") }

    assert_equal 422, error.status
    assert_equal "mandateId", error.field
    assert_equal 0, Pay::Subscription.count
  end

  test "subscribe still returns the subscription when adding pay_subscription_id fails" do
    @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", default: true)
    stub_subscribe
    stub_mollie_error(:patch, "customers/cst_8wmqcHMN4U/subscriptions/sub_rVKGtNd6s3", status: 500, title: "Internal Server Error")

    subscription = @pay_customer.subscribe(plan: "basic_monthly")

    assert subscription.persisted?
    assert_equal "active", subscription.status
    assert_nil subscription.metadata["pay_subscription_id"]
  end

  test "subscribe with a mandate in Mollie test mode" do
    with_mollie_cassette("subscriptions/subscribe_with_mandate") do
      user = User.create!(email: "subscribe-with-mandate@example.com", name: "Sam Subscriber")
      pay_customer = user.set_payment_processor(:mollie)
      pay_customer.api_record
      ::Mollie::Customer::Mandate.create(customer_id: pay_customer.processor_id, method: "directdebit",
        consumer_name: "Sam Subscriber", consumer_account: "NL55INGB0000000000", signature_date: "2026-12-14",
        mandate_reference: "PAY-MOLLIE-VCR-1")

      subscription = pay_customer.subscribe(plan: "basic_monthly", quantity: 2)

      assert_equal "active", subscription.status
      assert_equal 2, subscription.quantity
      mollie_subscription = ::Mollie::Customer::Subscription.get(subscription.processor_id, customer_id: pay_customer.processor_id)
      assert_equal 39_98, Pay::Mollie::Amount.to_subunits(mollie_subscription.amount)
      assert_equal "Basic (monthly) (default)", mollie_subscription.description
      assert_equal Pay::Mollie.webhook_url, mollie_subscription.webhook_url
      assert_equal subscription.id, mollie_subscription.metadata.pay_subscription_id
      assert_equal "basic_monthly", mollie_subscription.metadata.pay_plan
    end
  end

  # == sync_subscriptions

  test "sync_subscriptions syncs every Mollie subscription of the customer" do
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, fixture: :subscriptions_list_with_canceled)

    subscriptions = @pay_customer.sync_subscriptions

    assert_equal %w[sub_rVKGtNd6s3 sub_0ldCanceL], subscriptions.map(&:processor_id)
    assert_equal %w[active canceled], subscriptions.map(&:status)
    assert_equal 2, @pay_customer.subscriptions.count

    @pay_customer.sync_subscriptions
    assert_equal 2, @pay_customer.subscriptions.count, "syncing twice creates nothing new"
  end

  test "sync_subscriptions pages through the list" do
    first_page = mollie_json(:subscriptions_list_with_canceled)
    first_page["_embedded"]["subscriptions"].pop
    first_page["_links"]["next"] = {"href" => "#{SUBSCRIPTIONS_URL}?from=sub_0ldCanceL&limit=250", "type" => "application/hal+json"}
    second_page = mollie_json(:subscriptions_list_with_canceled)
    second_page["_embedded"]["subscriptions"].shift
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, response: first_page)
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {from: "sub_0ldCanceL", limit: "250"}, response: second_page)

    assert_equal %w[sub_rVKGtNd6s3 sub_0ldCanceL], @pay_customer.sync_subscriptions.map(&:processor_id)
  end

  test "sync_subscriptions leaves out Mollie subscriptions that were not created through Pay" do
    list = mollie_json(:subscriptions_list_with_canceled)
    list["_embedded"]["subscriptions"].last["metadata"] = nil
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, response: list)

    assert_equal %w[sub_rVKGtNd6s3], @pay_customer.sync_subscriptions.map(&:processor_id)
  end

  test "sync_subscriptions returns nothing for a customer not yet at Mollie" do
    assert_equal [], create_mollie_customer(processor_id: nil).sync_subscriptions
    assert_not_requested(:any, /api\.mollie\.com/)
  end
end
