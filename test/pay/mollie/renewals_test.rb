require "test_helper"

class Pay::Mollie::RenewalsTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  SUBSCRIPTION_PATH = "customers/cst_8wmqcHMN4U/subscriptions/sub_rVKGtNd6s3".freeze
  FAILED_AT = "2027-01-12T06:00:00+00:00".freeze
  RETRY_AT = "2027-01-13T06:00:00+00:00".freeze

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
    @pay_subscription = @pay_customer.subscriptions.create!(
      processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active"
    )
    @subscription_stub = stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription)
  end

  # == handle_failed_payment

  test "handle_failed_payment marks the subscription past_due and records the failed payment" do
    result = Pay::Mollie.handle_failed_payment(failed_payment)

    @pay_subscription.reload
    assert_equal @pay_subscription, result
    assert_equal "past_due", @pay_subscription.status
    assert_equal "tr_Fail01", @pay_subscription.data["mollie_failed_payment_id"]
    assert_equal "2027-01-12T06:00:00Z", @pay_subscription.data["mollie_failed_payment_at"]
    assert_equal "insufficient_funds", @pay_subscription.data["mollie_failure_reason"]
    assert_predicate @pay_subscription, :past_due?
    assert_not @pay_subscription.active?
  end

  test "handle_failed_payment works without a failure reason" do
    Pay::Mollie.handle_failed_payment(failed_payment(details: nil))

    @pay_subscription.reload
    assert_equal "past_due", @pay_subscription.status
    assert_not @pay_subscription.data.key?("mollie_failure_reason")
  end

  test "handle_failed_payment keeps the subscription's other data" do
    @pay_subscription.update!(data: {"app_key" => "kept"})

    Pay::Mollie.handle_failed_payment(failed_payment)

    assert_equal "kept", @pay_subscription.reload.data["app_key"]
  end

  test "handle_failed_payment re-syncs the subscription and keeps past_due while Mollie retries" do
    Pay::Mollie.handle_failed_payment(failed_payment)

    assert_requested @subscription_stub
    assert_equal "past_due", @pay_subscription.reload.status
  end

  test "handle_failed_payment turns into canceled when Mollie already canceled the subscription" do
    travel_to Time.zone.parse("2027-02-04 12:00") do
      stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription_canceled)

      Pay::Mollie.handle_failed_payment(failed_payment)

      @pay_subscription.reload
      assert_equal "canceled", @pay_subscription.status
      assert_equal Time.zone.parse("2027-02-03T09:15:00+00:00"), @pay_subscription.ends_at
      assert_not @pay_subscription.active?
    end
  end

  test "handle_failed_payment keeps the failure when the re-sync fails" do
    stub_mollie_error(:get, SUBSCRIPTION_PATH, status: 503, title: "Service Unavailable")

    result = Pay::Mollie.handle_failed_payment(failed_payment)

    assert_equal "past_due", result.status
    assert_equal "past_due", @pay_subscription.reload.status
  end

  test "handle_failed_payment sends the payment-failed email" do
    Pay::Mollie.handle_failed_payment(failed_payment)

    assert_enqueued_email_with Pay::UserMailer, :payment_failed, params: {
      pay_customer: @pay_customer,
      pay_subscription: @pay_subscription,
      mollie_payment_id: "tr_Fail01",
      mollie_failure_reason: "insufficient_funds"
    }
    assert_equal ["tr_Fail01"], @pay_subscription.reload.data["mollie_payment_failed_emails"]
  end

  test "the payment-failed email renders for a Mollie customer" do
    perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) { Pay::Mollie.handle_failed_payment(failed_payment) }

    mail = ActionMailer::Base.deliveries.last
    assert_equal [@pay_customer.email], mail.to
    assert_match "Your payment was declined", mail.html_part&.body&.to_s || mail.body.to_s
  end

  test "handle_failed_payment sends one email per failed payment, also when handled three times" do
    3.times { Pay::Mollie.handle_failed_payment(failed_payment) }

    assert_enqueued_emails 1
    assert_equal "past_due", @pay_subscription.reload.status
  end

  test "handle_failed_payment sends another email for the next failed retry" do
    Pay::Mollie.handle_failed_payment(failed_payment)
    Pay::Mollie.handle_failed_payment(failed_payment(id: "tr_Fail02", createdAt: RETRY_AT))

    assert_enqueued_emails 2
    @pay_subscription.reload
    assert_equal "tr_Fail02", @pay_subscription.data["mollie_failed_payment_id"]
    assert_equal %w[tr_Fail01 tr_Fail02], @pay_subscription.data["mollie_payment_failed_emails"]
  end

  test "handle_failed_payment keeps a bounded list of notified payments" do
    ids = (1..12).map { |i| "tr_Old#{i}" }
    @pay_subscription.update!(data: {"mollie_payment_failed_emails" => ids})

    Pay::Mollie.handle_failed_payment(failed_payment)

    notified = @pay_subscription.reload.data["mollie_payment_failed_emails"]
    assert_equal Pay::Mollie::Renewals::NOTIFIED_LIMIT, notified.size
    assert_equal "tr_Fail01", notified.last
  end

  test "handle_failed_payment sends no email when payment_failed emails are off" do
    Pay.emails.payment_failed = false
    Pay::Mollie.handle_failed_payment(failed_payment)

    assert_no_enqueued_emails
    assert_equal "past_due", @pay_subscription.reload.status
    assert_nil @pay_subscription.data["mollie_payment_failed_emails"]
  ensure
    Pay.emails.payment_failed = true
  end

  test "handle_failed_payment fires mollie.subscription.past_due once per failed payment" do
    events = capture_events("mollie.subscription") do
      2.times { Pay::Mollie.handle_failed_payment(failed_payment) }
      Pay::Mollie.handle_failed_payment(failed_payment(id: "tr_Fail02", createdAt: RETRY_AT))
    end

    assert_equal ["mollie.subscription.past_due"] * 2, events.map(&:first)
    assert_instance_of Pay::Mollie::Subscription, events.first.last
    assert_equal @pay_subscription.id, events.first.last.id
    assert_predicate events.first.last, :past_due?
  end

  test "handle_failed_payment finds the subscription through metadata" do
    payment = failed_payment(subscriptionId: nil)
    payment.metadata.pay_subscription_id = @pay_subscription.id

    Pay::Mollie.handle_failed_payment(payment)

    assert_equal "past_due", @pay_subscription.reload.status
  end

  test "handle_failed_payment ignores other payments" do
    {
      "a paid renewal" => mollie_object(::Mollie::Payment, :payment_recurring),
      "a failed first payment" => mollie_object(::Mollie::Payment, :payment, status: "failed"),
      "an unknown subscription" => failed_payment(subscriptionId: "sub_Unknown").tap { |payment| payment.metadata.pay_subscription_id = -1 },
      "an unknown customer" => failed_payment(customerId: "cst_Unknown")
    }.each do |description, payment|
      assert_nil Pay::Mollie.handle_failed_payment(payment), description
    end

    assert_equal "active", @pay_subscription.reload.status
    assert_no_enqueued_emails
  end

  test "handle_failed_payment ignores a payment of a Mollie subscription the Pay subscription moved on from" do
    @pay_subscription.update!(processor_id: "sub_ResumeD")

    assert_nil Pay::Mollie.handle_failed_payment(failed_payment)
    assert_equal "active", @pay_subscription.reload.status
    assert_no_enqueued_emails
  end

  test "handle_failed_payment ignores a failure older than a paid renewal it has seen" do
    Pay::Mollie.handle_paid_payment(paid_payment(createdAt: RETRY_AT))

    events = capture_events("mollie.subscription") { Pay::Mollie.handle_failed_payment(failed_payment) }

    assert_equal "active", @pay_subscription.reload.status
    assert_nil @pay_subscription.data["mollie_failed_payment_id"]
    assert_no_enqueued_emails
    assert_empty events
  end

  test "handle_failed_payment doesn't replace a newer recorded failure with an older one" do
    Pay::Mollie.handle_failed_payment(failed_payment(id: "tr_Fail02", createdAt: RETRY_AT))
    Pay::Mollie.handle_failed_payment(failed_payment)

    assert_equal "tr_Fail02", @pay_subscription.reload.data["mollie_failed_payment_id"]
    assert_enqueued_emails 1
  end

  # == handle_paid_payment

  test "handle_paid_payment clears the failure and sets the subscription active again" do
    Pay::Mollie.handle_failed_payment(failed_payment)

    result = Pay::Mollie.handle_paid_payment(paid_payment)

    @pay_subscription.reload
    assert_equal @pay_subscription, result
    assert_equal "active", @pay_subscription.status
    assert_predicate @pay_subscription, :active?
    Pay::Mollie::Renewals::FAILURE_KEYS.each { |key| assert_not @pay_subscription.data.key?(key), key }
    assert_equal "2027-01-13T06:00:00Z", @pay_subscription.data["mollie_last_paid_payment_at"]
    assert_equal ["tr_Fail01"], @pay_subscription.data["mollie_payment_failed_emails"]
  end

  test "handle_paid_payment is safe to run twice" do
    Pay::Mollie.handle_failed_payment(failed_payment)

    2.times { Pay::Mollie.handle_paid_payment(paid_payment) }

    assert_equal "active", @pay_subscription.reload.status
  end

  test "handle_paid_payment doesn't clear a failure with an older paid payment" do
    Pay::Mollie.handle_failed_payment(failed_payment(createdAt: RETRY_AT))

    Pay::Mollie.handle_paid_payment(paid_payment(createdAt: FAILED_AT))

    @pay_subscription.reload
    assert_equal "past_due", @pay_subscription.status
    assert_equal "tr_Fail01", @pay_subscription.data["mollie_failed_payment_id"]
  end

  test "handle_paid_payment leaves a subscription Mollie canceled alone" do
    @pay_subscription.update!(status: "canceled", ends_at: 1.day.ago, data: {"mollie_failed_payment_id" => "tr_Fail01", "mollie_failed_payment_at" => FAILED_AT})

    Pay::Mollie.handle_paid_payment(paid_payment)

    @pay_subscription.reload
    assert_equal "canceled", @pay_subscription.status
    assert_nil @pay_subscription.data["mollie_failed_payment_id"]
  end

  test "handle_paid_payment remembers the newest paid renewal" do
    Pay::Mollie.handle_paid_payment(paid_payment(createdAt: RETRY_AT))
    Pay::Mollie.handle_paid_payment(paid_payment(id: "tr_Older", createdAt: FAILED_AT))

    assert_equal "2027-01-13T06:00:00Z", @pay_subscription.reload.data["mollie_last_paid_payment_at"]
    assert_equal "active", @pay_subscription.status
  end

  test "handle_paid_payment ignores other payments" do
    @pay_subscription.update!(status: "past_due", data: {"mollie_failed_payment_id" => "tr_Fail01"})

    assert_nil Pay::Mollie.handle_paid_payment(failed_payment)
    assert_nil Pay::Mollie.handle_paid_payment(mollie_object(::Mollie::Payment, :payment))
    @pay_subscription.update!(processor_id: "sub_ResumeD")
    assert_nil Pay::Mollie.handle_paid_payment(paid_payment)

    assert_equal "past_due", @pay_subscription.reload.status
  end

  private

  def failed_payment(details: {failureReason: "insufficient_funds"}, **overrides)
    json = mollie_json(:payment_recurring, id: "tr_Fail01", status: "failed", createdAt: FAILED_AT, failedAt: FAILED_AT, paidAt: nil, **overrides)
    json["details"] = details&.deep_stringify_keys
    ::Mollie::Payment.new(::Mollie::Util.nested_underscore_keys(json))
  end

  def paid_payment(**overrides)
    mollie_object(::Mollie::Payment, :payment_recurring, id: "tr_Retry01", createdAt: RETRY_AT, paidAt: RETRY_AT, **overrides)
  end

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
end
