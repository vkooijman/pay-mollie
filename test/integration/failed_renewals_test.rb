require "test_helper"

# Failed renewals end to end: Mollie's payment webhooks go through the real dispatcher, charge and
# subscription sync and Pay::Mollie::Renewals; only Mollie's API is stubbed.
class FailedRenewalsTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  SUBSCRIPTION_PATH = "customers/cst_8wmqcHMN4U/subscriptions/sub_rVKGtNd6s3".freeze

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
    @pay_subscription = @pay_customer.subscriptions.create!(
      processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active"
    )
    @notification = Pay::Mollie::Webhooks::Notification.new
    stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription)
    stub_payment("tr_Fail01", status: "failed", createdAt: "2027-01-12T06:00:00+00:00", failedAt: "2027-01-12T06:00:05+00:00", paidAt: nil, details: {failureReason: "insufficient_funds"})
    stub_payment("tr_Retry01", createdAt: "2027-01-13T06:00:00+00:00", paidAt: "2027-01-13T06:00:05+00:00")
  end

  test "a failed recurring payment makes the subscription past_due and sends one email, even when delivered 3 times" do
    events = capture_events("mollie.subscription.past_due") do
      3.times { @notification.call({"id" => "tr_Fail01"}) }
    end

    @pay_subscription.reload
    assert_equal "past_due", @pay_subscription.status
    assert_equal "tr_Fail01", @pay_subscription.data["mollie_failed_payment_id"]
    assert_equal "insufficient_funds", @pay_subscription.data["mollie_failure_reason"]
    assert_enqueued_emails 1
    assert_enqueued_email_with Pay::UserMailer, :payment_failed, params: {
      pay_customer: @pay_customer, pay_subscription: @pay_subscription,
      mollie_payment_id: "tr_Fail01", mollie_failure_reason: "insufficient_funds"
    }
    assert_equal 1, events.size
    assert_equal 0, Pay::Charge.count
  end

  test "a failed payment followed by Mollie canceling the subscription ends it" do
    @notification.call({"id" => "tr_Fail01"})
    assert_equal "past_due", @pay_subscription.reload.status

    travel_to Time.zone.parse("2027-02-04 12:00") do
      # Mollie canceled it after its retries; no webhook comes, the reconciliation job finds it
      stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription_canceled)
      Pay::Mollie::SyncSubscriptionsJob.perform_now

      @pay_subscription.reload
      assert_equal "canceled", @pay_subscription.status
      assert_equal Time.zone.parse("2027-02-03T09:15:00+00:00"), @pay_subscription.ends_at
      assert_not @pay_subscription.active?
      assert_not @pay_customer.subscribed?
    end
  end

  test "a failed payment whose subscription Mollie already canceled ends it" do
    travel_to Time.zone.parse("2027-02-04 12:00") do
      stub_mollie(:get, SUBSCRIPTION_PATH, fixture: :subscription_canceled)

      @notification.call({"id" => "tr_Fail01"})

      @pay_subscription.reload
      assert_equal "canceled", @pay_subscription.status
      assert_equal Time.zone.parse("2027-02-03T09:15:00+00:00"), @pay_subscription.ends_at
      assert_not @pay_subscription.active?
    end
  end

  test "a failed payment followed by a paid retry makes the subscription active again" do
    @notification.call({"id" => "tr_Fail01"})
    @notification.call({"id" => "tr_Retry01"})

    @pay_subscription.reload
    assert_equal "active", @pay_subscription.status
    assert_predicate @pay_subscription, :active?
    assert_nil @pay_subscription.data["mollie_failed_payment_id"]
    assert_equal @pay_subscription, Pay::Charge.find_by!(processor_id: "tr_Retry01").subscription

    # Mollie redelivers the old failure's webhook late: the subscription stays active
    @notification.call({"id" => "tr_Fail01"})
    assert_equal "active", @pay_subscription.reload.status
  end

  test "a late webhook of an earlier paid renewal doesn't clear a newer failure" do
    stub_payment("tr_RenewaL01", createdAt: "2026-12-12T06:00:00+00:00", paidAt: "2026-12-12T06:00:05+00:00")

    @notification.call({"id" => "tr_Fail01"})
    @notification.call({"id" => "tr_RenewaL01"})

    assert_equal "past_due", @pay_subscription.reload.status
  end

  private

  def stub_payment(id, **overrides)
    json = mollie_json(:payment_recurring, id: id, **overrides)
    stub_mollie(:get, "payments/#{id}", response: json, query: {embed: "refunds,chargebacks"})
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
