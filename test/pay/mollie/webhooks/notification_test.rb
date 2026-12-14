require "test_helper"

class Pay::Mollie::Webhooks::NotificationTest < ActiveSupport::TestCase
  include MollieWebhookTestHelpers

  FIRST_PAYMENT = "tr_7UhSN1zuXS".freeze
  RENEWAL = "tr_RenewaL01".freeze

  setup do
    @notification = Pay::Mollie::Webhooks::Notification.new
  end

  test "fetches the payment with its refunds and chargebacks embedded" do
    stub = stub_payment(:payment)

    record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) }

    assert_requested stub
    assert_requested :get, "https://api.mollie.com/v2/payments/#{FIRST_PAYMENT}?embed=refunds%2Cchargebacks"
  end

  test "accepts the event with symbol keys" do
    stub = stub_payment(:payment)
    record_webhook_hooks { @notification.call({id: FIRST_PAYMENT}) }
    assert_requested stub
  end

  test "always syncs the charge, with the fetched payment" do
    %w[paid open failed expired canceled].each do |status|
      stub_payment(:payment, status: status)

      calls = record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) }

      assert_equal 1, calls[:charge_sync].size, status
      args, kwargs = calls[:charge_sync].first
      assert_equal [FIRST_PAYMENT], args
      assert_instance_of ::Mollie::Payment, kwargs[:object]
      assert_equal FIRST_PAYMENT, kwargs[:object].id
      assert_equal status, kwargs[:object].status
    end
  end

  test "completes the checkout of a paid first payment" do
    stub_payment(:payment)

    calls = record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) }

    assert_equal 1, calls[:complete_checkout].size
    payment = calls[:complete_checkout].first.first.first
    assert_equal FIRST_PAYMENT, payment.id
    assert_equal "subscription", payment.metadata.pay_checkout
  end

  test "does not complete a checkout that is not paid" do
    %w[open pending failed expired canceled].each do |status|
      stub_payment(:payment, status: status)
      calls = record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) }
      assert_empty calls[:complete_checkout], status
    end
  end

  test "does not complete a checkout for a paid payment without checkout metadata" do
    stub_payment(:payment_recurring, id: RENEWAL)
    calls = record_webhook_hooks { @notification.call({"id" => RENEWAL}) }
    assert_empty calls[:complete_checkout]
  end

  test "syncs the subscription of a subscription payment" do
    %w[paid failed].each do |status|
      stub_payment(:payment_recurring, id: RENEWAL, status: status)

      calls = record_webhook_hooks { @notification.call({"id" => RENEWAL}) }

      assert_equal [[["sub_rVKGtNd6s3"], {customer_id: "cst_8wmqcHMN4U"}]], calls[:subscription_sync], status
    end
  end

  test "does not sync a subscription for a payment without one" do
    stub_payment(:payment)
    calls = record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) }
    assert_empty calls[:subscription_sync]
  end

  test "hands a failed renewal to the failed payment handler" do
    stub_payment(:payment_recurring, id: RENEWAL, status: "failed", paidAt: nil)

    calls = record_webhook_hooks { @notification.call({"id" => RENEWAL}) }

    assert_equal 1, calls[:handle_failed_payment].size
    assert_equal RENEWAL, calls[:handle_failed_payment].first.first.first.id
  end

  test "hands a failed renewal linked only by metadata to the failed payment handler" do
    stub_payment(:payment_recurring, id: RENEWAL, status: "failed", subscriptionId: nil)

    calls = record_webhook_hooks { @notification.call({"id" => RENEWAL}) }

    assert_equal 1, calls[:handle_failed_payment].size
    assert_empty calls[:subscription_sync]
  end

  test "does not treat other payments as failed renewals" do
    {
      "a paid renewal" => [:payment_recurring, {id: RENEWAL}],
      "a failed first payment" => [:payment, {status: "failed"}],
      "a failed one-off payment" => [:payment, {status: "failed", sequenceType: "oneoff", metadata: nil}],
      "a failed recurring payment without a subscription" => [:payment_recurring, {id: RENEWAL, status: "failed", subscriptionId: nil, metadata: {pay_subscription_id: nil}}]
    }.each do |description, (fixture, overrides)|
      stub_payment(fixture, **overrides)
      calls = record_webhook_hooks { @notification.call({"id" => overrides[:id] || FIRST_PAYMENT}) }
      assert_empty calls[:handle_failed_payment], description
    end
  end

  test "hands a paid renewal to the paid payment handler, after the subscription sync" do
    stub_payment(:payment_recurring, id: RENEWAL)
    order = []
    calls = record_webhook_hooks(
      subscription_sync: ->(*, **) { order << :subscription_sync },
      handle_paid_payment: ->(*) { order << :handle_paid_payment }
    ) { @notification.call({"id" => RENEWAL}) }

    assert_equal 1, calls[:handle_paid_payment].size
    assert_equal RENEWAL, calls[:handle_paid_payment].first.first.first.id
    assert_equal %i[subscription_sync handle_paid_payment], order
    assert_empty calls[:handle_failed_payment]
  end

  test "hands the failed payment handler the payment after the subscription sync" do
    stub_payment(:payment_recurring, id: RENEWAL, status: "failed", paidAt: nil)
    order = []
    record_webhook_hooks(
      subscription_sync: ->(*, **) { order << :subscription_sync },
      handle_failed_payment: ->(*) { order << :handle_failed_payment }
    ) { @notification.call({"id" => RENEWAL}) }

    assert_equal %i[subscription_sync handle_failed_payment], order
  end

  test "does not treat other payments as paid renewals" do
    {
      "a failed renewal" => [:payment_recurring, {id: RENEWAL, status: "failed"}],
      "a paid first payment" => [:payment, {}],
      "a paid recurring payment without a subscription" => [:payment_recurring, {id: RENEWAL, subscriptionId: nil, metadata: {pay_subscription_id: nil}}]
    }.each do |description, (fixture, overrides)|
      stub_payment(fixture, **overrides)
      calls = record_webhook_hooks { @notification.call({"id" => overrides[:id] || FIRST_PAYMENT}) }
      assert_empty calls[:handle_paid_payment], description
    end
  end

  test "syncs the mandate of a first payment" do
    stub_payment(:payment)

    calls = record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) }

    assert_equal [[["mdt_h3gAaD5zP"], {customer_id: "cst_8wmqcHMN4U"}]], calls[:payment_method_sync]
  end

  test "does not sync a mandate for a renewal or a first payment without one" do
    stub_payment(:payment_recurring, id: RENEWAL)
    calls = record_webhook_hooks { @notification.call({"id" => RENEWAL}) }
    assert_empty calls[:payment_method_sync]

    stub_payment(:payment, status: "open", mandateId: nil)
    calls = record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) }
    assert_empty calls[:payment_method_sync]
  end

  test "fires a named event for each payment status" do
    Pay::Mollie::Webhooks::Notification::STATUSES.each do |status|
      stub_payment(:payment, status: status)

      events = capture_events("mollie.payment") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }

      assert_equal ["mollie.payment.#{status}"], events.map(&:first)
      assert_instance_of ::Mollie::Payment, events.first.last
      assert_equal FIRST_PAYMENT, events.first.last.id
    end
  end

  test "fires no status event for a status pay-mollie doesn't know" do
    stub_payment(:payment, status: "authorized")
    events = capture_events("mollie.payment") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_empty events
  end

  test "named events reach an app subscriber" do
    stub_payment(:payment)
    received = []
    subscriber = Pay::Webhooks.configure { |events| events.subscribe "mollie.payment.paid", ->(payment) { received << payment } }

    record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) }

    assert_equal [FIRST_PAYMENT], received.map(&:id)
    assert_predicate received.first, :paid?
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  test "fires refunded when a payment without a local charge has a refunded amount" do
    stub_payment(:payment, amountRefunded: {value: "5.00", currency: "EUR"})

    events = capture_events("mollie.payment") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }

    assert_equal %w[mollie.payment.paid mollie.payment.refunded], events.map(&:first)
  end

  test "fires refunded only when the refunded amount differs from the local charge's" do
    charge = create_charge(amount_refunded: 0)
    stub_payment(:payment, amountRefunded: {value: "5.00", currency: "EUR"})
    events = capture_events("mollie.payment.refunded") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_equal 1, events.size

    charge.update!(amount_refunded: 5_00)
    events = capture_events("mollie.payment.refunded") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_empty events

    stub_payment(:payment, amountRefunded: {value: "19.99", currency: "EUR"})
    events = capture_events("mollie.payment.refunded") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_equal 1, events.size
  end

  test "fires refunded for a new pending refund, and not again when Mollie processes it" do
    charge = create_charge(amount_refunded: 0)
    pending = {"_embedded" => {"refunds" => [mollie_json(:refund, amount: {value: "5.00", currency: "EUR"}, status: "pending")]}}
    stub_mollie(:get, "payments/#{FIRST_PAYMENT}", response: mollie_json(:payment).merge(pending), query: {embed: "refunds,chargebacks"})

    events = capture_events("mollie.payment.refunded") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_equal 1, events.size

    charge.update!(amount_refunded: 5_00)
    processed = {"_embedded" => {"refunds" => [mollie_json(:refund, amount: {value: "5.00", currency: "EUR"}, status: "refunded")]}}
    stub_mollie(:get, "payments/#{FIRST_PAYMENT}", response: mollie_json(:payment, amountRefunded: {value: "5.00", currency: "EUR"}).merge(processed), query: {embed: "refunds,chargebacks"})

    events = capture_events("mollie.payment.refunded") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_empty events
  end

  test "fires no refunded event for a payment without refunds" do
    stub_payment(:payment)
    events = capture_events("mollie.payment.refunded") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_empty events

    stub_payment(:payment_open)
    events = capture_events("mollie.payment.refunded") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_empty events
  end

  test "fires charged_back only when the charged-back amount differs from the local charge's" do
    stub_payment(:payment, amountChargedBack: {value: "19.99", currency: "EUR"})
    events = capture_events("mollie.payment") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_equal %w[mollie.payment.paid mollie.payment.charged_back], events.map(&:first)

    create_charge(data: {"amount_charged_back" => 19_99})
    events = capture_events("mollie.payment.charged_back") { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_empty events
  end

  test "processing the same notification twice changes nothing the second time" do
    stub_payment(:payment, amountRefunded: {value: "5.00", currency: "EUR"})
    # Stands in for Pay::Mollie::Charge.sync: update-or-create the charge from the payment
    charge_sync = ->(payment_id, object:) {
      customer = Pay::Customer.find_by!(processor: "mollie", processor_id: object.customer_id)
      charge = customer.charges.find_or_initialize_by(processor_id: payment_id)
      charge.update!(amount: Pay::Mollie::Amount.to_subunits(object.amount), amount_refunded: Pay::Mollie::Amount.to_subunits(object.amount_refunded))
      charge
    }
    create_mollie_customer

    first = capture_events("mollie.payment") { record_webhook_hooks(charge_sync: charge_sync) { @notification.call({"id" => FIRST_PAYMENT}) } }
    snapshot = Pay::Charge.all.map(&:attributes)
    second = capture_events("mollie.payment") { record_webhook_hooks(charge_sync: charge_sync) { @notification.call({"id" => FIRST_PAYMENT}) } }

    assert_equal 1, Pay::Charge.count
    assert_equal snapshot, Pay::Charge.all.map(&:attributes)
    assert_equal %w[mollie.payment.paid mollie.payment.refunded], first.map(&:first)
    assert_equal %w[mollie.payment.paid], second.map(&:first), "refunded is fired once; the status event on every notification"
  end

  test "ignores a payment Mollie doesn't know" do
    stub_request(:get, %r{\Ahttps://api\.mollie\.com/v2/payments/tr_Gone01}).to_return(
      status: 404,
      body: {status: 404, title: "Not Found", detail: "No payment exists with token tr_Gone01."}.to_json,
      headers: {"Content-Type" => "application/hal+json"}
    )

    calls = nil
    events = capture_events("mollie.payment") { calls = record_webhook_hooks { @notification.call({"id" => "tr_Gone01"}) } }

    assert_empty events
    assert calls.values.all?(&:empty?)
  end

  test "ignores a not-found error raised while syncing" do
    stub_payment(:payment_recurring, id: RENEWAL)
    not_found = ->(*, **) { raise wrapped(::Mollie::ResourceNotFoundError.new({"status" => 404, "title" => "Not Found", "detail" => "No subscription exists"})) }

    assert_nothing_raised { record_webhook_hooks(subscription_sync: not_found) { @notification.call({"id" => RENEWAL}) } }
  end

  test "raises other Mollie errors so the job is retried" do
    stub_request(:get, %r{\Ahttps://api\.mollie\.com/v2/payments/tr_7UhSN1zuXS\?}).to_return(
      status: 503,
      body: {status: 503, title: "Service Unavailable", detail: "Try again later"}.to_json,
      headers: {"Content-Type" => "application/hal+json"}
    )

    error = assert_raises(Pay::Mollie::Error) { record_webhook_hooks { @notification.call({"id" => FIRST_PAYMENT}) } }
    assert_equal 503, error.status
  end

  test "raises errors from the sync methods" do
    stub_payment(:payment)
    boom = ->(*, **) { raise ActiveRecord::StatementInvalid, "database is gone" }

    assert_raises(ActiveRecord::StatementInvalid) { record_webhook_hooks(charge_sync: boom) { @notification.call({"id" => FIRST_PAYMENT}) } }
  end

  test "ignores ids that are not payments" do
    calls = nil
    events = capture_events("mollie") { calls = record_webhook_hooks { @notification.call({"id" => "re_4qqhO89gsT"}) } }

    assert_empty events
    assert calls.values.all?(&:empty?)
    assert_not_requested :any, /api\.mollie\.com/
  end

  private

  # A Pay::Mollie::Error with the given Mollie error as its cause, as pay-mollie raises them
  def wrapped(mollie_error)
    raise mollie_error
  rescue ::Mollie::Exception => e
    begin
      raise Pay::Mollie::Error, e
    rescue Pay::Mollie::Error => error
      error
    end
  end

  def stub_payment(fixture, **overrides)
    id = overrides[:id] || mollie_json(fixture)["id"]
    stub_mollie(:get, "payments/#{id}", response: mollie_json(fixture, **overrides), query: {embed: "refunds,chargebacks"})
  end

  # The [type, payload] of the Pay webhook events instrumented in the block whose type starts with prefix.
  def capture_events(prefix)
    events = []
    subscriber = ActiveSupport::Notifications.subscribe(/\Apay\.#{Regexp.escape(prefix)}/) do |name, *, payload|
      events << [name.delete_prefix("pay."), payload]
    end
    yield
    events
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def create_charge(**attributes)
    customer = create_mollie_customer
    customer.charges.create!(processor_id: FIRST_PAYMENT, amount: 19_99, currency: "eur", **attributes)
  end
end
