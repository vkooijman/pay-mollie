require "test_helper"

# Pay::Mollie::Subscription#cancel, #cancel_now!, #resume, #swap, #change_quantity ([pay-mollie] 6)
class Pay::Mollie::SubscriptionLifecycleTest < ActiveSupport::TestCase
  SUBSCRIPTIONS_PATH = "customers/cst_8wmqcHMN4U/subscriptions".freeze
  SUBSCRIPTIONS_URL = "#{MollieTestHelpers::MOLLIE_API}/#{SUBSCRIPTIONS_PATH}".freeze
  SUBSCRIPTION_PATH = "#{SUBSCRIPTIONS_PATH}/sub_rVKGtNd6s3".freeze
  SUBSCRIPTION_URL = "#{MollieTestHelpers::MOLLIE_API}/#{SUBSCRIPTION_PATH}".freeze
  NOW = Time.zone.parse("2026-12-20 12:00")

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
    travel_to NOW
  end

  def create_pay_subscription(**attributes)
    @pay_customer.subscriptions.create!({
      processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", quantity: 1, status: "active",
      current_period_start: Time.zone.parse("2026-12-12"), current_period_end: Time.zone.parse("2027-01-12"),
      payment_method_id: "mdt_h3gAaD5zP",
      metadata: {"pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => 1}
    }.merge(attributes))
  end

  # The Mollie subscription JSON for `subscription` (its id in the metadata), with overrides.
  # `metadata:` is merged in as is (mollie_json would camelize its keys).
  def subscription_json(subscription, fixture = :subscription, metadata: {}, **overrides)
    json = mollie_json(fixture, **overrides)
    json["metadata"] = json["metadata"].merge("pay_subscription_id" => subscription.id).merge(metadata.deep_stringify_keys)
    json
  end

  def stub_get(subscription, fixture = :subscription, path: SUBSCRIPTION_PATH, **overrides)
    stub_mollie(:get, path, response: subscription_json(subscription, fixture, **overrides))
  end

  def stub_delete(subscription, path: SUBSCRIPTION_PATH)
    stub_mollie(:delete, path, response: subscription_json(subscription, :subscription_canceled))
  end

  def stub_list(subscriptions = [])
    stub_mollie(:get, SUBSCRIPTIONS_PATH, query: {limit: "250"},
      response: {"count" => subscriptions.size, "_embedded" => {"subscriptions" => subscriptions}, "_links" => {}})
  end

  # Stubs a PATCH of a Mollie subscription that answers like Mollie: the subscription with the
  # sent attributes applied. `next_payment_date:` is what Mollie answers as nextPaymentDate.
  def stub_update(id: "sub_rVKGtNd6s3", base: mollie_json(:subscription), next_payment_date: nil)
    stub_request(:patch, "#{SUBSCRIPTIONS_URL}/#{id}").to_return do |request|
      sent = JSON.parse(request.body)
      body = base.merge(sent).merge("id" => id)
      body["nextPaymentDate"] = next_payment_date if next_payment_date
      body["nextPaymentDate"] = sent["startDate"] if sent["startDate"]
      {status: 200, body: body.to_json, headers: {"Content-Type" => "application/hal+json"}}
    end
  end

  # Stubs creating a Mollie subscription that answers with what was sent, as `id`.
  def stub_create(id: "sub_NewAfterResume")
    stub_request(:post, SUBSCRIPTIONS_URL).to_return do |request|
      sent = JSON.parse(request.body)
      body = mollie_json(:subscription).merge(sent).merge("id" => id, "nextPaymentDate" => sent["startDate"])
      {status: 201, body: body.to_json, headers: {"Content-Type" => "application/hal+json"}}
    end
  end

  def request_body(method, url)
    body = nil
    assert_requested(method, url) { |request| body = JSON.parse(request.body) }
    body
  end

  # == cancel

  test "cancel cancels at Mollie and keeps access until the end of the paid-through day" do
    subscription = create_pay_subscription
    get = stub_get(subscription)
    delete = stub_delete(subscription)

    subscription.cancel

    assert_requested get
    assert_requested delete
    subscription.reload
    assert_equal Time.zone.parse("2027-01-12 23:59:59"), subscription.ends_at
    assert_equal "active", subscription.status
    assert subscription.active?
    assert subscription.on_grace_period?
    assert subscription.canceled?
    assert subscription.resumable?
    assert @pay_customer.subscribed?

    travel_to Time.zone.parse("2027-01-13 00:00:01") do
      refute subscription.active?
      refute subscription.on_grace_period?
      refute subscription.resumable?
      assert subscription.ended?
    end
  end

  test "cancel reads the paid-through date from Mollie's next payment date" do
    subscription = create_pay_subscription(current_period_end: Time.zone.parse("2027-01-01"))
    stub_get(subscription, next_payment_date: "2027-01-15")
    stub_delete(subscription)

    subscription.cancel

    assert_equal Time.zone.parse("2027-01-15 23:59:59"), subscription.reload.ends_at
  end

  test "cancel falls back to current_period_end when Mollie has no next payment date" do
    subscription = create_pay_subscription(current_period_end: Time.zone.parse("2027-01-10"))
    json = subscription_json(subscription)
    json.delete("nextPaymentDate")
    stub_mollie(:get, SUBSCRIPTION_PATH, response: json)
    stub_delete(subscription)

    subscription.cancel

    assert_equal Time.zone.parse("2027-01-10 23:59:59"), subscription.reload.ends_at
  end

  test "cancel saves ends_at before it cancels at Mollie, so a sync in between keeps it" do
    subscription = create_pay_subscription
    stub_get(subscription)
    ends_at_during_delete = :not_called
    stub_request(:delete, SUBSCRIPTION_URL).to_return do
      ends_at_during_delete = Pay::Subscription.find(subscription.id).ends_at
      {status: 200, body: subscription_json(subscription, :subscription_canceled).to_json, headers: {"Content-Type" => "application/hal+json"}}
    end

    subscription.cancel

    assert_equal Time.zone.parse("2027-01-12 23:59:59"), ends_at_during_delete
  end

  test "cancel rolls back ends_at when Mollie refuses the cancel" do
    subscription = create_pay_subscription
    stub_get(subscription)
    stub_mollie_error(:delete, SUBSCRIPTION_PATH, status: 500, title: "Internal Server Error")

    assert_raises(Pay::Mollie::Error) { subscription.cancel }

    subscription.reload
    assert_nil subscription.ends_at
    assert_equal "active", subscription.status
    refute subscription.canceled?
  end

  test "cancel accepts and ignores unknown options" do
    subscription = create_pay_subscription
    stub_get(subscription)
    stub_delete(subscription)

    subscription.cancel(prorate: true, invoice_now: true)

    assert subscription.reload.on_grace_period?
  end

  test "cancel does nothing for a subscription that is already canceled" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))

    assert_nil subscription.cancel
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "cancel cancels a past due subscription immediately" do
    subscription = create_pay_subscription(status: "past_due", data: {"mollie_failed_payment_id" => "tr_Failed01"})
    delete = stub_delete(subscription)

    subscription.cancel

    assert_requested delete
    subscription.reload
    assert_equal "canceled", subscription.status
    assert_equal NOW, subscription.ends_at
    refute subscription.active?
  end

  test "cancel with past_due_cancel_now: false keeps a past due subscription until the paid-through date" do
    subscription = create_pay_subscription(status: "past_due", data: {"mollie_failed_payment_id" => "tr_Failed01"})
    stub_get(subscription)
    stub_delete(subscription)

    subscription.cancel(past_due_cancel_now: false)

    subscription.reload
    assert_equal "past_due", subscription.status
    assert_equal Time.zone.parse("2027-01-12 23:59:59"), subscription.ends_at
  end

  test "cancel cancels an incomplete subscription immediately" do
    subscription = create_pay_subscription(status: "incomplete")
    stub_delete(subscription)

    subscription.cancel

    assert_equal "canceled", subscription.reload.status
    assert_equal NOW, subscription.ends_at
  end

  test "cancel cancels immediately when the paid-through date has passed" do
    subscription = create_pay_subscription(current_period_end: Time.zone.parse("2026-12-01"))
    json = subscription_json(subscription)
    json.delete("nextPaymentDate")
    stub_mollie(:get, SUBSCRIPTION_PATH, response: json)
    stub_delete(subscription)

    subscription.cancel

    assert_equal "canceled", subscription.reload.status
    assert_equal NOW, subscription.ends_at
  end

  test "a cancelled subscription stays on its grace period when Mollie's canceled subscription is synced" do
    subscription = create_pay_subscription
    stub_get(subscription)
    stub_delete(subscription)
    subscription.cancel

    Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: ::Mollie::Customer::Subscription.new(
      ::Mollie::Util.nested_underscore_keys(subscription_json(subscription, :subscription_canceled))
    ))

    subscription.reload
    assert_equal "active", subscription.status
    assert subscription.on_grace_period?
    assert_equal Time.zone.parse("2027-01-12"), subscription.current_period_end
  end

  # == cancel_now!

  test "cancel_now! cancels at Mollie and ends the subscription now" do
    subscription = create_pay_subscription
    delete = stub_delete(subscription)

    subscription.cancel_now!

    assert_requested delete
    subscription.reload
    assert_equal "canceled", subscription.status
    assert_equal NOW, subscription.ends_at
    refute subscription.active?
    refute subscription.on_grace_period?
    refute @pay_customer.subscribed?
  end

  test "cancel_now! accepts Jumpstart's invoice_now: and other options" do
    subscription = create_pay_subscription
    stub_delete(subscription)

    subscription.cancel_now!(invoice_now: true, prorate: true)

    assert_equal "canceled", subscription.reload.status
  end

  test "cancel_now! during the grace period ends it now, treating Mollie's already-canceled answer as done" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))
    stub_mollie_error(:delete, SUBSCRIPTION_PATH, status: 422, title: "Unprocessable Entity", detail: "The subscription has been canceled")
    get = stub_get(subscription, :subscription_canceled)

    subscription.cancel_now!

    assert_requested get
    subscription.reload
    assert_equal "canceled", subscription.status
    assert_equal NOW, subscription.ends_at
  end

  test "cancel_now! treats a subscription Mollie no longer knows as canceled" do
    subscription = create_pay_subscription
    stub_mollie_error(:delete, SUBSCRIPTION_PATH, status: 404, title: "Not Found", detail: "No subscription exists with token sub_rVKGtNd6s3.")

    subscription.cancel_now!

    assert_equal "canceled", subscription.reload.status
  end

  test "cancel_now! raises and leaves the subscription alone when Mollie refuses and it is still active there" do
    subscription = create_pay_subscription
    stub_mollie_error(:delete, SUBSCRIPTION_PATH, status: 422, title: "Unprocessable Entity", detail: "Something else")
    stub_get(subscription)

    error = assert_raises(Pay::Mollie::Error) { subscription.cancel_now! }

    assert_equal 422, error.status
    subscription.reload
    assert_equal "active", subscription.status
    assert_nil subscription.ends_at
  end

  test "cancel_now! raises on server errors without checking Mollie again" do
    subscription = create_pay_subscription
    stub_mollie_error(:delete, SUBSCRIPTION_PATH, status: 503, title: "Service Unavailable")

    assert_raises(Pay::Mollie::Error) { subscription.cancel_now! }
    assert_not_requested(:get, SUBSCRIPTION_URL)
    assert_nil subscription.reload.ends_at
  end

  test "cancel_now! does nothing for a subscription that has ended" do
    subscription = create_pay_subscription(status: "canceled", ends_at: 1.day.ago)

    subscription.cancel_now!

    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "destroying an active subscription cancels it at Mollie" do
    subscription = create_pay_subscription
    delete = stub_delete(subscription)

    subscription.destroy!

    assert_requested delete
    refute Pay::Subscription.exists?(subscription.id)
  end

  test "destroying a subscription Mollie already canceled does not fail" do
    subscription = create_pay_subscription
    stub_mollie_error(:delete, SUBSCRIPTION_PATH, status: 404, title: "Not Found")

    assert_nothing_raised { subscription.destroy! }
    refute Pay::Subscription.exists?(subscription.id)
  end

  # == resume

  test "resume outside the grace period raises without calling Mollie" do
    subscription = create_pay_subscription

    error = assert_raises(Pay::Mollie::Error) { subscription.resume }

    assert_equal "You can only resume subscriptions within their grace period", error.message
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "resume after the grace period raises" do
    subscription = create_pay_subscription(status: "canceled", ends_at: 1.hour.ago)

    assert_raises(Pay::Mollie::Error) { subscription.resume }
    refute subscription.resumable?
  end

  test "resume creates a new Mollie subscription starting on the old paid-through date and moves to it" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))
    @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP", default: true)
    stub_get(subscription, :subscription_canceled)
    stub_list([subscription_json(subscription, :subscription_canceled)])
    stub_create

    assert_same subscription, subscription.resume

    body = request_body(:post, SUBSCRIPTIONS_URL)
    assert_equal "2027-01-12", body["startDate"]
    assert_equal({"value" => "19.99", "currency" => "EUR"}, body["amount"])
    assert_equal "1 month", body["interval"]
    assert_equal "Basic (monthly) (default)", body["description"]
    assert_equal "mdt_h3gAaD5zP", body["mandateId"]
    assert_equal({"pay_subscription_id" => subscription.id, "pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => 1}, body["metadata"])
    assert_requested(:post, SUBSCRIPTIONS_URL) { |request| assert_mollie_webhook_url(request) }

    subscription.reload
    assert_equal "sub_NewAfterResume", subscription.processor_id
    assert_equal ["sub_rVKGtNd6s3"], subscription.data["mollie_previous_subscription_ids"]
    assert_nil subscription.ends_at
    assert_equal "active", subscription.status
    assert_equal Time.zone.parse("2027-01-12"), subscription.current_period_end
    assert subscription.active?
    refute subscription.canceled?
    assert_equal 1, Pay::Subscription.count
    assert_equal "sub_NewAfterResume", subscription.api_record.id
  end

  test "a payment of the resumed Mollie subscription links to the same Pay subscription" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))
    stub_get(subscription, :subscription_canceled)
    stub_list
    stub_create
    subscription.resume

    payment = mollie_object(::Mollie::Payment, :payment_recurring, subscription_id: "sub_NewAfterResume")
    payment.metadata.pay_subscription_id = subscription.id

    assert_equal subscription, Pay::Mollie::Subscription.find_for_payment(payment)
  end

  test "resume keeps earlier ids in the history and uses the old mandate without a default payment method" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"),
      data: {"mollie_previous_subscription_ids" => ["sub_0lder"], "other" => "kept"})
    stub_get(subscription, :subscription_canceled, mandate_id: "mdt_0ldMandate")
    stub_list
    stub_create

    subscription.resume

    assert_equal "mdt_0ldMandate", request_body(:post, SUBSCRIPTIONS_URL)["mandateId"]
    assert_equal ["sub_0lder", "sub_rVKGtNd6s3"], subscription.reload.data["mollie_previous_subscription_ids"]
    assert_equal "kept", subscription.data["other"]
  end

  test "resume makes the description unique when a live subscription uses it" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))
    stub_get(subscription, :subscription_canceled)
    stub_list([mollie_json(:subscription, id: "sub_0ther")])
    stub_create

    subscription.resume

    assert_match(/\ABasic \(monthly\) \(default\) [A-Za-z0-9]{6}\z/, request_body(:post, SUBSCRIPTIONS_URL)["description"])
  end

  test "resume uses a quantity changed during the grace period" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))
    subscription.change_quantity(3)
    stub_get(subscription, :subscription_canceled)
    stub_list
    stub_create

    subscription.resume

    body = request_body(:post, SUBSCRIPTIONS_URL)
    assert_equal({"value" => "59.97", "currency" => "EUR"}, body["amount"])
    assert_equal 3, body["metadata"]["pay_quantity"]
    assert_equal 3, subscription.reload.quantity
  end

  test "resume only clears ends_at when the cancel never reached Mollie" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))
    stub_get(subscription)

    subscription.resume

    assert_not_requested(:post, SUBSCRIPTIONS_URL)
    subscription.reload
    assert_equal "sub_rVKGtNd6s3", subscription.processor_id
    assert_nil subscription.ends_at
  end

  test "resume leaves the subscription alone when Mollie refuses the new subscription" do
    ends_at = Time.zone.parse("2027-01-12 23:59:59")
    subscription = create_pay_subscription(ends_at: ends_at)
    stub_get(subscription, :subscription_canceled)
    stub_list
    stub_mollie_error(:post, SUBSCRIPTIONS_PATH, status: 422, title: "Unprocessable Entity", detail: "The mandate is invalid", field: "mandateId")

    error = assert_raises(Pay::Mollie::Error) { subscription.resume }

    assert_equal "mandateId", error.field
    subscription.reload
    assert_equal "sub_rVKGtNd6s3", subscription.processor_id
    assert_equal ends_at, subscription.ends_at
    assert_nil subscription.data.to_h["mollie_previous_subscription_ids"]
  end

  # == swap

  test "swap updates the Mollie subscription's amount, interval, description and metadata" do
    subscription = create_pay_subscription(quantity: 2)
    get = stub_get(subscription, metadata: {pay_quantity: 2, app_key: "kept"})
    stub_list([subscription_json(subscription)])
    stub_update(next_payment_date: "2027-01-12")

    assert_same subscription, subscription.swap("basic_yearly", prorate: true, proration_behavior: "none")

    assert_requested get
    body = request_body(:patch, SUBSCRIPTION_URL)
    assert_equal({"value" => "398.00", "currency" => "EUR"}, body["amount"])
    assert_equal "12 months", body["interval"]
    assert_equal "Basic (yearly) (default)", body["description"]
    assert_equal({"pay_subscription_id" => subscription.id, "pay_name" => "default", "pay_plan" => "basic_yearly", "pay_quantity" => 2, "app_key" => "kept"}, body["metadata"])
    assert_requested(:patch, SUBSCRIPTION_URL, times: 1)

    assert_equal "basic_yearly", subscription.processor_plan
    assert_equal "basic_yearly", subscription.reload.processor_plan
    assert_equal 2, subscription.quantity
    assert_equal "active", subscription.status
    assert_equal Time.zone.parse("2027-01-12"), subscription.current_period_end
    # The paid month keeps its start; the yearly interval applies from the next payment
    assert_equal Time.zone.parse("2026-12-12"), subscription.current_period_start
  end

  test "swap keeps the next payment date when Mollie moves it after an interval change" do
    subscription = create_pay_subscription
    stub_get(subscription)
    stub_list
    stub_update(next_payment_date: "2027-12-12")

    subscription.swap("basic_yearly")

    assert_requested(:patch, SUBSCRIPTION_URL, times: 2)
    assert_requested(:patch, SUBSCRIPTION_URL) { |request| JSON.parse(request.body) == {"startDate" => "2027-01-12"} }
    assert_equal Time.zone.parse("2027-01-12"), subscription.reload.current_period_end
  end

  test "swap during the grace period resumes the subscription first" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))
    stub_get(subscription, :subscription_canceled)
    stub_list
    stub_create
    new_record = subscription_json(subscription, id: "sub_NewAfterResume")
    stub_mollie(:get, "#{SUBSCRIPTIONS_PATH}/sub_NewAfterResume", response: new_record)
    stub_update(id: "sub_NewAfterResume", base: new_record, next_payment_date: "2027-01-12")

    subscription.swap("basic_yearly")

    assert_requested(:post, SUBSCRIPTIONS_URL)
    assert_equal "12 months", request_body(:patch, "#{SUBSCRIPTIONS_URL}/sub_NewAfterResume")["interval"]
    subscription.reload
    assert_equal "sub_NewAfterResume", subscription.processor_id
    assert_equal "basic_yearly", subscription.processor_plan
    assert_nil subscription.ends_at
    assert subscription.active?
  end

  test "swap on an ended subscription raises without calling Mollie" do
    subscription = create_pay_subscription(status: "canceled", ends_at: 1.day.ago)

    assert_raises(Pay::Mollie::Error) { subscription.swap("basic_yearly") }
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "swap raises when the Mollie subscription is canceled" do
    subscription = create_pay_subscription
    stub_get(subscription, :subscription_canceled)

    error = assert_raises(Pay::Mollie::Error) { subscription.swap("basic_yearly") }

    assert_match "canceled", error.message
    assert_not_requested(:patch, SUBSCRIPTION_URL)
    assert_equal "basic_monthly", subscription.reload.processor_plan
  end

  test "swap checks the plan before calling Mollie" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))

    assert_raises(Pay::Mollie::Error) { subscription.swap("unknown_plan") }
    assert_raises(ArgumentError) { subscription.swap(nil) }
    assert_not_requested(:any, /api\.mollie\.com/)
    assert subscription.reload.on_grace_period?
  end

  test "swap wraps Mollie's errors" do
    subscription = create_pay_subscription
    stub_get(subscription)
    stub_list
    stub_mollie_error(:patch, SUBSCRIPTION_PATH, status: 422, title: "Unprocessable Entity", field: "interval")

    error = assert_raises(Pay::Mollie::Error) { subscription.swap("basic_yearly") }

    assert_equal "interval", error.field
    assert_equal "basic_monthly", subscription.reload.processor_plan
  end

  # == change_quantity

  test "change_quantity updates the amount and pay_quantity at Mollie" do
    subscription = create_pay_subscription(metadata: {"pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => 1, "app_key" => "kept"})
    stub_update

    assert_same subscription, subscription.change_quantity(3, prorate: true)

    body = request_body(:patch, SUBSCRIPTION_URL)
    assert_equal({"value" => "59.97", "currency" => "EUR"}, body["amount"])
    assert_equal({"pay_subscription_id" => subscription.id, "pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => 3, "app_key" => "kept"}, body["metadata"])
    assert_nil body["interval"]
    assert_equal 3, subscription.quantity
    assert_equal 3, subscription.reload.quantity
    assert_equal "active", subscription.status
  end

  test "change_quantity rejects quantities below 1" do
    subscription = create_pay_subscription

    assert_raises(ArgumentError) { subscription.change_quantity(0) }
    assert_raises(ArgumentError) { subscription.change_quantity(-2) }
    assert_raises(ArgumentError) { subscription.change_quantity("many") }
    assert_raises(ArgumentError) { subscription.change_quantity(nil) }
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "change_quantity during the grace period only changes the local quantity" do
    subscription = create_pay_subscription(ends_at: Time.zone.parse("2027-01-12 23:59:59"))

    subscription.change_quantity(4)

    assert_not_requested(:any, /api\.mollie\.com/)
    subscription.reload
    assert_equal 4, subscription.quantity
    assert_equal 4, subscription.metadata["pay_quantity"]
    assert subscription.on_grace_period?
  end

  test "change_quantity on an ended subscription raises" do
    subscription = create_pay_subscription(status: "canceled", ends_at: 1.day.ago)

    assert_raises(Pay::Mollie::Error) { subscription.change_quantity(2) }
    assert_not_requested(:any, /api\.mollie\.com/)
  end

  test "change_quantity wraps Mollie's errors and keeps the local quantity" do
    subscription = create_pay_subscription
    stub_mollie_error(:patch, SUBSCRIPTION_PATH, status: 422, title: "Unprocessable Entity", detail: "Canceled subscriptions cannot be updated")

    assert_raises(Pay::Mollie::Error) { subscription.change_quantity(2) }
    assert_equal 1, subscription.reload.quantity
  end

  # == not supported

  test "retrying failed payments and paying open invoices are not supported" do
    subscription = create_pay_subscription(status: "past_due")

    assert_raises(Pay::NotSupportedError) { subscription.retry_failed_payment }
    assert_raises(Pay::NotSupportedError) { subscription.pay_open_invoices }
  end

  test "resumable? is true only on the grace period" do
    refute create_pay_subscription.resumable?
    assert create_pay_subscription(processor_id: "sub_2", ends_at: 1.day.from_now).resumable?
    refute create_pay_subscription(processor_id: "sub_3", ends_at: 1.day.ago).resumable?
  end
end
