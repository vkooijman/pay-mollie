require "test_helper"

class Pay::Mollie::SubscriptionTest < ActiveSupport::TestCase
  SUBSCRIPTION_PATH = "customers/cst_8wmqcHMN4U/subscriptions/sub_rVKGtNd6s3".freeze

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
  end

  # A ::Mollie::Customer::Subscription from a fixture. `metadata:` replaces the metadata as is
  # (mollie_json would camelize its keys).
  def mollie_subscription(fixture = :subscription, metadata: nil, **overrides)
    json = mollie_json(fixture, **overrides)
    json["metadata"] = metadata.deep_stringify_keys if metadata
    ::Mollie::Customer::Subscription.new(::Mollie::Util.nested_underscore_keys(json))
  end

  def create_pay_subscription(**attributes)
    @pay_customer.subscriptions.create!({
      processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active"
    }.merge(attributes))
  end

  # == sync: creating and finding records

  test "sync creates a Pay subscription from an active Mollie subscription" do
    object = mollie_subscription

    subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", customer_id: "cst_8wmqcHMN4U", object: object)

    assert_instance_of Pay::Mollie::Subscription, subscription
    assert subscription.persisted?
    assert_equal @pay_customer, subscription.customer
    assert_equal "sub_rVKGtNd6s3", subscription.processor_id
    assert_equal "default", subscription.name
    assert_equal "basic_monthly", subscription.processor_plan
    assert_equal 1, subscription.quantity
    assert_equal "active", subscription.status
    assert_equal "mdt_h3gAaD5zP", subscription.payment_method_id
    assert_equal Time.zone.parse("2027-01-12"), subscription.current_period_end
    assert_equal Time.zone.parse("2026-12-12"), subscription.current_period_start
    assert_nil subscription.ends_at
    assert_nil subscription.trial_ends_at
    assert_equal "basic_monthly", subscription.metadata["pay_plan"]
    assert_equal "sub_rVKGtNd6s3", subscription.object["id"]
    assert_equal Time.parse("2026-12-12T10:01:31+00:00"), subscription.created_at
    assert_same object, subscription.api_record
    assert subscription.active?
    assert @pay_customer.subscribed?
  end

  test "sync fetches the Mollie subscription through its customer" do
    stub = stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription)

    subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", customer_id: "cst_8wmqcHMN4U")

    assert_requested stub
    assert_equal "active", subscription.status
  end

  test "sync without a customer id uses the customer of the local subscription" do
    create_pay_subscription(status: "incomplete")
    stub = stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription)

    subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3")

    assert_requested stub
    assert_equal "active", subscription.status
  end

  test "sync without a customer id or local subscription returns nil without calling Mollie" do
    assert_nil Pay::Mollie::Subscription.sync("sub_unknown")
  end

  test "sync updates the subscription found by processor id and is safe to run twice" do
    existing = create_pay_subscription(status: "incomplete", quantity: 5)

    2.times { Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription) }

    assert_equal 1, Pay::Subscription.count
    existing.reload
    assert_equal "active", existing.status
    assert_equal 1, existing.quantity
  end

  test "sync finds the subscription by pay_subscription_id and moves it to the new Mollie subscription" do
    existing = create_pay_subscription(processor_id: "sub_0ldCanceL", ends_at: 3.days.from_now)
    object = mollie_subscription(id: "sub_NewAfterResume",
      metadata: {pay_subscription_id: existing.id, pay_name: "default", pay_plan: "basic_monthly", pay_quantity: 1})

    subscription = Pay::Mollie::Subscription.sync("sub_NewAfterResume", object: object)

    assert_equal existing, subscription
    assert_equal "sub_NewAfterResume", subscription.reload.processor_id
    assert_equal "active", subscription.status
    assert_nil subscription.ends_at
    assert_equal 1, Pay::Subscription.count
  end

  test "sync leaves a Pay subscription alone when its old canceled Mollie subscription is synced" do
    existing = create_pay_subscription(processor_id: "sub_NewAfterResume", current_period_end: Time.zone.parse("2027-01-12"))
    old = mollie_subscription(:subscription_canceled, id: "sub_0ldCanceL",
      metadata: {pay_subscription_id: existing.id, pay_name: "default", pay_plan: "basic_monthly", pay_quantity: 1})

    assert_nil Pay::Mollie::Subscription.sync("sub_0ldCanceL", object: old)

    existing.reload
    assert_equal "sub_NewAfterResume", existing.processor_id
    assert_equal "active", existing.status
    assert_nil existing.ends_at
  end

  test "sync does not match pay_subscription_id across customers" do
    other = create_mollie_customer(processor_id: "cst_0therCust")
    foreign = other.subscriptions.create!(processor_id: "sub_foreign", name: "default", processor_plan: "basic_monthly", status: "active")
    object = mollie_subscription(metadata: {pay_subscription_id: foreign.id, pay_name: "default", pay_plan: "basic_monthly", pay_quantity: 1})

    subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: object)

    refute_equal foreign, subscription
    assert_equal @pay_customer, subscription.customer
    assert_equal "sub_foreign", foreign.reload.processor_id
  end

  test "sync returns nil when the Mollie customer is not a Pay customer" do
    object = mollie_subscription(customer_id: "cst_unknown")

    assert_nil Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: object)
    assert_equal 0, Pay::Subscription.count
  end

  test "sync skips an unknown Mollie subscription that was not created through Pay" do
    object = mollie_subscription(metadata: {})

    assert_nil Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: object)
    assert_equal 0, Pay::Subscription.count
  end

  test "sync keeps the plan and quantity of a known subscription whose metadata lacks them" do
    existing = create_pay_subscription(processor_plan: "basic_yearly", quantity: 4)

    Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(metadata: {}))

    existing.reload
    assert_equal "basic_yearly", existing.processor_plan
    assert_equal 4, existing.quantity
  end

  test "sync names a new subscription after the name argument, then pay_name, then Pay's default" do
    named = Pay::Mollie::Subscription.sync("sub_1", object: mollie_subscription(id: "sub_1"), name: "team")
    from_metadata = Pay::Mollie::Subscription.sync("sub_2", object: mollie_subscription(id: "sub_2",
      metadata: {pay_name: "seats", pay_plan: "basic_monthly"}))
    default = Pay::Mollie::Subscription.sync("sub_3", object: mollie_subscription(id: "sub_3", metadata: {pay_plan: "basic_monthly"}))

    assert_equal "team", named.name
    assert_equal "seats", from_metadata.name
    assert_equal Pay.default_product_name, default.name
  end

  test "sync reads the quantity from integer or string metadata and defaults to 1" do
    integer = Pay::Mollie::Subscription.sync("sub_1", object: mollie_subscription(id: "sub_1", metadata: {pay_plan: "basic_monthly", pay_quantity: 3}))
    string = Pay::Mollie::Subscription.sync("sub_2", object: mollie_subscription(id: "sub_2", metadata: {pay_plan: "basic_monthly", pay_quantity: "7"}))
    missing = Pay::Mollie::Subscription.sync("sub_3", object: mollie_subscription(id: "sub_3", metadata: {pay_plan: "basic_monthly"}))

    assert_equal 3, integer.quantity
    assert_equal 7, string.quantity
    assert_equal 1, missing.quantity
  end

  test "sync leaves payment_method_id alone when the Mollie subscription has no mandate" do
    existing = create_pay_subscription(payment_method_id: "mdt_h3gAaD5zP")

    Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(mandate_id: nil))

    assert_equal "mdt_h3gAaD5zP", existing.reload.payment_method_id
  end

  test "sync raises a Pay::Mollie::Error when Mollie does not know the subscription" do
    stub_mollie_error(:get, SUBSCRIPTION_PATH, status: 404, title: "Not Found", detail: "No subscription exists with token sub_rVKGtNd6s3.")

    error = assert_raises(Pay::Mollie::Error) do
      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", customer_id: "cst_8wmqcHMN4U")
    end
    assert error.not_found?
  end

  # == sync: status mapping

  test "a pending Mollie subscription is incomplete" do
    subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(status: "pending"))

    assert_equal "incomplete", subscription.status
    assert subscription.incomplete?
    refute subscription.active?
    refute @pay_customer.subscribed?
  end

  test "a suspended Mollie subscription is past due" do
    create_pay_subscription

    subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(status: "suspended"))

    assert_equal "past_due", subscription.status
    refute subscription.active?
    refute @pay_customer.subscribed?
  end

  test "an active Mollie subscription keeps a past_due set after a failed renewal payment" do
    existing = create_pay_subscription(status: "past_due", data: {"mollie_failed_payment_id" => "tr_Failed01"})

    Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription)

    existing.reload
    assert_equal "past_due", existing.status
    assert_equal "tr_Failed01", existing.data["mollie_failed_payment_id"]
  end

  test "an active Mollie subscription becomes active again once the failed payment is cleared" do
    existing = create_pay_subscription(status: "past_due", data: {})

    Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription)

    assert_equal "active", existing.reload.status
  end

  test "an active Mollie subscription keeps an ends_at set by a cancel that has not reached Mollie yet" do
    ends_at = Time.zone.parse("2027-01-12")
    existing = create_pay_subscription(ends_at: ends_at)

    Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription)

    assert_equal ends_at, existing.reload.ends_at
  end

  test "a canceled Mollie subscription stays active until the end of the grace period" do
    travel_to Time.zone.parse("2026-12-20 12:00") do
      ends_at = Time.zone.parse("2027-01-12")
      existing = create_pay_subscription(ends_at: ends_at, current_period_start: Time.zone.parse("2026-12-12"), current_period_end: ends_at)

      subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))

      assert_equal existing, subscription
      subscription.reload
      assert_equal "active", subscription.status
      assert_equal ends_at, subscription.ends_at
      assert_equal ends_at, subscription.current_period_end, "a canceled Mollie subscription has no nextPaymentDate: keep the period"
      assert_equal Time.zone.parse("2026-12-12"), subscription.current_period_start
      assert subscription.active?
      assert subscription.on_grace_period?
      assert subscription.canceled?
      assert @pay_customer.subscribed?
    end
  end

  test "a canceled Mollie subscription is canceled once its grace period has passed" do
    ends_at = Time.zone.parse("2027-01-12")
    existing = create_pay_subscription(ends_at: ends_at)

    travel_to Time.zone.parse("2027-01-13") do
      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))

      existing.reload
      assert_equal "canceled", existing.status
      assert_equal ends_at, existing.ends_at
      refute existing.active?
      refute existing.on_grace_period?
      refute @pay_customer.subscribed?
    end
  end

  test "a subscription canceled outside the app keeps access until the end of its paid period" do
    existing = create_pay_subscription(current_period_start: Time.zone.parse("2027-01-12"), current_period_end: Time.zone.parse("2027-02-12"))
    paid_through = Time.zone.parse("2027-02-12").end_of_day.change(usec: 0)

    travel_to Time.zone.parse("2027-02-03 10:00") do
      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))

      existing.reload
      assert_equal "active", existing.status
      assert_equal paid_through, existing.ends_at
      assert existing.on_grace_period?
      assert @pay_customer.subscribed?

      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))
      assert_equal paid_through, existing.reload.ends_at
    end

    travel_to paid_through + 1.second do
      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))

      existing.reload
      assert_equal "canceled", existing.status
      assert_equal paid_through, existing.ends_at
      refute @pay_customer.subscribed?
    end
  end

  test "a subscription canceled outside the app after its paid period is canceled at once" do
    existing = create_pay_subscription(current_period_end: Time.zone.parse("2027-01-12"))

    travel_to Time.zone.parse("2027-02-03 10:00") do
      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))

      assert_equal "canceled", existing.reload.status
      assert_equal Time.parse("2027-02-03T09:15:00+00:00"), existing.ends_at
    end
  end

  test "a subscription Mollie canceled after failed retries is canceled at once" do
    existing = create_pay_subscription(status: "past_due", data: {"mollie_failed_payment_id" => "tr_Failed01"})

    travel_to Time.zone.parse("2027-02-03 10:00") do
      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))

      existing.reload
      assert_equal "canceled", existing.status
      assert_equal Time.parse("2027-02-03T09:15:00+00:00"), existing.ends_at
      refute existing.active?
      refute existing.on_grace_period?
      refute @pay_customer.subscribed?
    end
  end

  test "a past due subscription canceled locally stays past due during its grace period" do
    travel_to Time.zone.parse("2026-12-20") do
      existing = create_pay_subscription(status: "past_due", ends_at: Time.zone.parse("2027-01-12"), data: {"mollie_failed_payment_id" => "tr_Failed01"})

      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))

      assert_equal "past_due", existing.reload.status
    end
  end

  test "a completed Mollie subscription without canceledAt is canceled now" do
    freeze_time do
      existing = create_pay_subscription

      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(status: "completed", next_payment_date: nil))

      existing.reload
      assert_equal "canceled", existing.status
      assert_equal Time.current, existing.ends_at
      refute existing.active?
    end
  end

  test "syncing a canceled Mollie subscription twice keeps its ends_at" do
    existing = create_pay_subscription
    Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(status: "canceled", canceled_at: nil, next_payment_date: nil))
    first_ends_at = existing.reload.ends_at

    travel 1.hour do
      Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(status: "canceled", canceled_at: nil, next_payment_date: nil))
    end

    assert_equal first_ends_at, existing.reload.ends_at
  end

  test "an unknown canceled Mollie subscription is created as canceled" do
    subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(:subscription_canceled))

    assert_equal "canceled", subscription.status
    assert_equal Time.parse("2027-02-03T09:15:00+00:00"), subscription.ends_at
    assert_nil subscription.current_period_end
  end

  # == sync: current period

  test "sync keeps the period start when the interval changes but the next payment date doesn't" do
    create_pay_subscription(processor_plan: "daily", current_period_start: Time.zone.parse("2027-01-11"), current_period_end: Time.zone.parse("2027-01-12"))

    subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(interval: "1 month", next_payment_date: "2027-01-12"))

    assert_equal Time.zone.parse("2027-01-11"), subscription.current_period_start
    assert_equal Time.zone.parse("2027-01-12"), subscription.current_period_end

    renewed = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: mollie_subscription(interval: "1 month", next_payment_date: "2027-02-12"))

    assert_equal Time.zone.parse("2027-01-12"), renewed.current_period_start
    assert_equal Time.zone.parse("2027-02-12"), renewed.current_period_end
  end

  {
    ["1 month", "2027-01-12"] => "2026-12-12",
    ["1 month", "2027-03-31"] => "2027-02-28",
    ["1 month", "2028-03-31"] => "2028-02-29",
    ["1 month", "2027-05-31"] => "2027-04-30",
    ["12 months", "2028-02-29"] => "2027-02-28",
    ["12 months", "2027-01-31"] => "2026-01-31",
    ["14 days", "2027-03-01"] => "2027-02-15",
    ["1 week", "2027-01-03"] => "2026-12-27"
  }.each do |(interval, next_payment_date), period_start|
    test "the current period for #{interval} with next payment on #{next_payment_date} starts on #{period_start}" do
      object = mollie_subscription(interval: interval, next_payment_date: next_payment_date)

      subscription = Pay::Mollie::Subscription.sync("sub_rVKGtNd6s3", object: object)

      assert_equal Time.zone.parse(next_payment_date), subscription.current_period_end
      assert_equal Time.zone.parse(period_start), subscription.current_period_start
    end
  end

  # == find_for_payment

  test "find_for_payment finds the subscription by the payment's subscription id" do
    subscription = create_pay_subscription

    assert_equal subscription, Pay::Mollie::Subscription.find_for_payment(mollie_object(::Mollie::Payment, :payment_recurring))
  end

  test "find_for_payment falls back to pay_subscription_id in the payment's metadata" do
    subscription = create_pay_subscription(processor_id: "sub_NewAfterResume")
    payment = mollie_object(::Mollie::Payment, :payment_recurring)
    payment.metadata.pay_subscription_id = subscription.id

    assert_equal subscription, Pay::Mollie::Subscription.find_for_payment(payment)
  end

  test "find_for_payment is scoped to the payment's customer" do
    other = create_mollie_customer(processor_id: "cst_0therCust")
    foreign = other.subscriptions.create!(processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active")
    payment = mollie_object(::Mollie::Payment, :payment_recurring)
    payment.metadata.pay_subscription_id = foreign.id

    assert_nil Pay::Mollie::Subscription.find_for_payment(payment)
  end

  test "find_for_payment returns nil for a payment of an unknown customer or without links" do
    create_pay_subscription

    assert_nil Pay::Mollie::Subscription.find_for_payment(mollie_object(::Mollie::Payment, :payment_recurring, customer_id: "cst_unknown"))
    json = mollie_json(:payment_recurring, subscription_id: nil).merge("metadata" => "order 12")
    one_off = ::Mollie::Payment.new(::Mollie::Util.nested_underscore_keys(json))
    assert_nil Pay::Mollie::Subscription.find_for_payment(one_off)
  end

  # == unique_description

  test "unique_description returns the base description when no live subscription uses it" do
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, fixture: :subscriptions_list_with_canceled)

    assert_equal "Basic (yearly) (default)", Pay::Mollie::Subscription.unique_description(@pay_customer, "Basic (yearly) (default)")
  end

  test "unique_description adds a suffix when a live subscription uses the description" do
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, fixture: :subscriptions_list_with_canceled)

    description = Pay::Mollie::Subscription.unique_description(@pay_customer, "Basic (monthly) (default)")

    assert_match(/\ABasic \(monthly\) \(default\) [A-Za-z0-9]{6}\z/, description)
  end

  test "unique_description ignores canceled subscriptions and the excepted one" do
    list = mollie_json(:subscriptions_list_with_canceled)
    list["_embedded"]["subscriptions"].first["description"] = "Something else"
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, response: list)

    # sub_0ldCanceL, canceled, still has the description
    assert_equal "Basic (monthly) (default)", Pay::Mollie::Subscription.unique_description(@pay_customer, "Basic (monthly) (default)")
    assert_equal "Something else", Pay::Mollie::Subscription.unique_description(@pay_customer, "Something else", except: "sub_rVKGtNd6s3")
  end

  test "unique_description reads every page of subscriptions" do
    first_page = mollie_json(:subscriptions_list_with_canceled)
    first_page["_embedded"]["subscriptions"] = [first_page["_embedded"]["subscriptions"].last]
    first_page["_links"]["next"] = {"href" => "#{MollieTestHelpers::MOLLIE_API}/customers/cst_8wmqcHMN4U/subscriptions?from=sub_rVKGtNd6s3&limit=250", "type" => "application/hal+json"}
    second_page = mollie_json(:subscriptions_list_with_canceled)
    second_page["_embedded"]["subscriptions"] = [second_page["_embedded"]["subscriptions"].first]
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"}, response: first_page)
    next_page = stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {from: "sub_rVKGtNd6s3", limit: "250"}, response: second_page)

    description = Pay::Mollie::Subscription.unique_description(@pay_customer, "Basic (monthly) (default)")

    assert_requested next_page
    refute_equal "Basic (monthly) (default)", description
  end

  test "unique_description returns the base for a customer not yet at Mollie" do
    pay_customer = create_mollie_customer(processor_id: nil)

    assert_equal "Basic", Pay::Mollie::Subscription.unique_description(pay_customer, "Basic")
  end

  # == instance methods

  test "api_record fetches the Mollie subscription once" do
    subscription = create_pay_subscription
    stub = stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription)

    assert_equal "sub_rVKGtNd6s3", subscription.api_record.id
    subscription.api_record

    assert_requested stub, times: 1
  end

  test "api_record wraps Mollie errors" do
    subscription = create_pay_subscription
    stub_mollie_error(:get, SUBSCRIPTION_PATH, status: 404, title: "Not Found")

    assert_raises(Pay::Mollie::Error) { subscription.api_record }
  end

  test "sync! fetches the subscription from Mollie and reloads it" do
    subscription = create_pay_subscription(status: "incomplete")
    stub = stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription_canceled)

    subscription.sync!

    assert_requested stub
    assert_equal "canceled", subscription.status
  end

  test "a Mollie subscription cannot be paused" do
    subscription = create_pay_subscription

    refute subscription.paused?
    assert_raises(Pay::NotSupportedError) { subscription.pause }
    assert_raises(Pay::NotSupportedError) { subscription.unpause }
  end
end
