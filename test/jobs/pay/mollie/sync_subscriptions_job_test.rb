require "test_helper"

class Pay::Mollie::SyncSubscriptionsJobTest < ActiveSupport::TestCase
  setup do
    @original_delay = Pay::Mollie::SyncSubscriptionsJob.sync_delay
    Pay::Mollie::SyncSubscriptionsJob.sync_delay = 0
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
  end

  teardown do
    Pay::Mollie::SyncSubscriptionsJob.sync_delay = @original_delay
  end

  test "syncs only subscriptions that aren't ended" do
    live = {
      "sub_Active" => create_subscription("sub_Active"),
      "sub_PastDue" => create_subscription("sub_PastDue", status: "past_due"),
      "sub_Incomplete" => create_subscription("sub_Incomplete", status: "incomplete"),
      "sub_Grace" => create_subscription("sub_Grace", ends_at: 1.week.from_now)
    }
    ended = create_subscription("sub_Ended", status: "canceled", ends_at: 1.day.ago)
    stubs = live.keys.index_with { |id| stub_subscription(id) }
    ended_stub = stub_subscription("sub_Ended")

    result = Pay::Mollie::SyncSubscriptionsJob.perform_now

    assert_equal({synced: 4, failed: 0}, result)
    stubs.each_value { |stub| assert_requested stub }
    assert_not_requested ended_stub
    assert_equal "canceled", ended.reload.status
    assert_equal "active", live["sub_Incomplete"].reload.status
  end

  test "syncs a subscription whose grace period ran out but still says active, so it becomes canceled" do
    subscription = create_subscription("sub_rVKGtNd6s3", ends_at: 1.day.ago)
    stub_mollie(:get, subscription_path("sub_rVKGtNd6s3"), fixture: :subscription_canceled)

    Pay::Mollie::SyncSubscriptionsJob.perform_now

    assert_equal "canceled", subscription.reload.status
  end

  test "picks up a cancellation done in the Mollie dashboard" do
    subscription = create_subscription("sub_rVKGtNd6s3")
    stub_mollie(:get, subscription_path("sub_rVKGtNd6s3"), fixture: :subscription_canceled)

    travel_to Time.zone.parse("2027-02-04 12:00") do
      Pay::Mollie::SyncSubscriptionsJob.perform_now

      subscription.reload
      assert_equal "canceled", subscription.status
      assert_equal Time.zone.parse("2027-02-03T09:15:00+00:00"), subscription.ends_at
      assert_not subscription.active?
    end
  end

  test "keeps going after one subscription fails to sync, and logs it" do
    failing = create_subscription("sub_Failing")
    other = create_subscription("sub_Other", status: "incomplete")
    stub_mollie_error(:get, subscription_path("sub_Failing"), status: 500, title: "Internal Server Error")
    stub_subscription("sub_Other")
    log = StringIO.new

    result = with_logger(Logger.new(log)) { Pay::Mollie::SyncSubscriptionsJob.perform_now }

    assert_equal({synced: 1, failed: 1}, result)
    assert_equal "active", other.reload.status
    assert_equal "active", failing.reload.status
    assert_match "Couldn't sync Mollie subscription sub_Failing", log.string
  end

  test "syncs only one Mollie customer's subscriptions when given its customer id" do
    mine = create_subscription("sub_Mine")
    other_customer = create_mollie_customer(processor_id: "cst_0therCust")
    other = other_customer.subscriptions.create!(processor_id: "sub_Theirs", name: "default", processor_plan: "basic_monthly", status: "active")
    mine_stub = stub_subscription("sub_Mine")
    other_stub = stub_mollie(:get, "customers/cst_0therCust/subscriptions/sub_Theirs", response: mollie_json(:subscription, id: "sub_Theirs", customerId: "cst_0therCust"))

    result = Pay::Mollie::SyncSubscriptionsJob.perform_now(customer_id: "cst_8wmqcHMN4U")

    assert_equal({synced: 1, failed: 0}, result)
    assert_requested mine_stub
    assert_not_requested other_stub
    assert mine.reload.active?
    assert other.reload.active?
  end

  test "skips subscriptions of other processors" do
    user = User.create!(email: "bob@example.com", name: "Bob")
    fake = user.set_payment_processor(:fake_processor, allow_fake: true)
    fake.subscriptions.create!(processor_id: "fake_sub", name: "default", processor_plan: "basic", status: "active")

    assert_empty Pay::Mollie::SyncSubscriptionsJob.subscriptions.to_a
    assert_equal({synced: 0, failed: 0}, Pay::Mollie::SyncSubscriptionsJob.perform_now)
  end

  test "waits sync_delay seconds between Mollie calls" do
    Pay::Mollie::SyncSubscriptionsJob.sync_delay = 0.5
    create_subscription("sub_One")
    create_subscription("sub_Two")
    create_subscription("sub_Three")
    %w[sub_One sub_Two sub_Three].each { |id| stub_subscription(id) }
    sleeps = []
    job = Pay::Mollie::SyncSubscriptionsJob.new

    job.stub(:sleep, ->(seconds) { sleeps << seconds }) { job.perform }

    assert_equal [0.5, 0.5], sleeps
  end

  test "can be enqueued with a customer id" do
    assert_enqueued_with(job: Pay::Mollie::SyncSubscriptionsJob, args: [{customer_id: "cst_8wmqcHMN4U"}]) do
      Pay::Mollie::SyncSubscriptionsJob.perform_later(customer_id: "cst_8wmqcHMN4U")
    end
  end

  private

  def create_subscription(processor_id, status: "active", **attributes)
    @pay_customer.subscriptions.create!(
      processor_id: processor_id, name: "default", processor_plan: "basic_monthly", status: status, **attributes
    )
  end

  def subscription_path(id)
    "customers/cst_8wmqcHMN4U/subscriptions/#{id}"
  end

  # An active Mollie subscription with this id
  def stub_subscription(id)
    stub_mollie(:get, subscription_path(id), response: mollie_json(:subscription, id: id))
  end

  def with_logger(logger)
    original = Rails.logger
    Rails.logger = logger
    yield
  ensure
    Rails.logger = original
  end
end
