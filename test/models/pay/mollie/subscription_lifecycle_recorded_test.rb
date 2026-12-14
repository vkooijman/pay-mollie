require "test_helper"

# The subscription lifecycle ([pay-mollie] 6) against Mollie test mode, replayed from VCR cassettes
# in test/vcr_cassettes/subscriptions/. Skipped until the cassettes are recorded:
#
#   MOLLIE_API_KEY=test_… bin/rails test test/models/pay/mollie/subscription_lifecycle_recorded_test.rb
#
# Each test creates its own Mollie customer with a SEPA Direct Debit test mandate (card mandates
# can't be created through the API) and a monthly subscription whose first payment is a month
# away, so no payment is made. Tests travel to the time the cassette was recorded, so dates in
# Mollie's answers line up with the clock on replay.
class Pay::Mollie::SubscriptionLifecycleRecordedTest < ActiveSupport::TestCase
  def with_lifecycle_cassette(name)
    with_mollie_cassette("subscriptions/#{name}") do
      travel_to(VCR.current_cassette.originally_recorded_at || Time.current) do
        yield start_subscription(name)
      end
    end
  end

  def start_subscription(name)
    pay_customer = create_mollie_customer(processor_id: nil, email: "lifecycle-#{name.dasherize}@example.com", name: "Lifecycle Test")
    pay_customer.api_record
    ::Mollie::Customer::Mandate.create(
      customer_id: pay_customer.processor_id,
      method: "directdebit",
      consumer_name: "Lifecycle Test",
      consumer_account: "NL55INGB0000000000",
      consumer_bic: "INGBNL2A",
      signature_date: Date.current.iso8601,
      mandate_reference: "PAY-MOLLIE-#{name.upcase.tr("_", "-")}"
    )
    pay_customer.subscribe(plan: "basic_monthly", start_date: Date.current + 1.month)
  end

  # The subscription as Mollie has it now.
  def mollie_subscription(subscription)
    ::Mollie::Customer::Subscription.get(subscription.processor_id, customer_id: subscription.customer.processor_id)
  end

  test "cancel cancels at Mollie and keeps access until the next payment date" do
    with_lifecycle_cassette("cancel") do |subscription|
      next_payment_date = mollie_subscription(subscription).next_payment_date

      subscription.cancel

      assert_equal "canceled", mollie_subscription(subscription).status
      subscription.reload
      assert_equal next_payment_date, subscription.ends_at.to_date
      assert subscription.on_grace_period?
      assert subscription.active?

      subscription.sync!
      assert_equal "active", subscription.status
      assert subscription.on_grace_period?
    end
  end

  test "cancel_now! cancels at once, and cancelling again is treated as done" do
    with_lifecycle_cassette("cancel_now") do |subscription|
      subscription.cancel_now!(invoice_now: true)

      assert_equal "canceled", mollie_subscription(subscription).status
      assert_equal "canceled", subscription.reload.status
      refute subscription.active?

      # Records what Mollie answers when a canceled subscription is canceled again
      assert_nothing_raised { subscription.send(:cancel_at_mollie) }
    end
  end

  test "resume creates a new Mollie subscription that starts on the old paid-through date" do
    with_lifecycle_cassette("resume") do |subscription|
      old_id = subscription.processor_id
      subscription.cancel
      ends_at = subscription.reload.ends_at

      subscription.resume

      subscription.reload
      refute_equal old_id, subscription.processor_id
      assert_equal [old_id], subscription.data["mollie_previous_subscription_ids"]
      assert_nil subscription.ends_at
      assert subscription.active?

      resumed = mollie_subscription(subscription)
      assert_equal "active", resumed.status
      assert_equal ends_at.to_date.iso8601, resumed.attributes["start_date"]
      assert_equal subscription.id, resumed.metadata.pay_subscription_id
    end
  end

  test "swap to another interval keeps the next payment date" do
    with_lifecycle_cassette("swap_interval") do |subscription|
      next_payment_date = mollie_subscription(subscription).next_payment_date

      subscription.swap("basic_yearly")

      swapped = mollie_subscription(subscription)
      assert_equal "12 months", swapped.interval
      assert_equal 199_00, Pay::Mollie::Amount.to_subunits(swapped.amount)
      assert_equal "basic_yearly", swapped.metadata.pay_plan
      assert_equal next_payment_date, swapped.next_payment_date
      assert_equal "basic_yearly", subscription.reload.processor_plan
    end
  end

  test "swap during the grace period resumes and then swaps" do
    with_lifecycle_cassette("swap_on_grace_period") do |subscription|
      subscription.cancel

      subscription.swap("basic_yearly")

      subscription.reload
      assert_nil subscription.ends_at
      assert_equal "basic_yearly", subscription.processor_plan
      assert_equal "12 months", mollie_subscription(subscription).interval
    end
  end

  test "change_quantity changes the amount from the next payment" do
    with_lifecycle_cassette("change_quantity") do |subscription|
      subscription.change_quantity(3)

      changed = mollie_subscription(subscription)
      assert_equal 59_97, Pay::Mollie::Amount.to_subunits(changed.amount)
      assert_equal 3, changed.metadata.pay_quantity
      assert_equal 3, subscription.reload.quantity
    end
  end
end
