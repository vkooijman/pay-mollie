require "test_helper"

# The whole path of a Mollie webhook: request → Pay::Webhook → Pay::Webhooks::ProcessJob →
# Pay::Mollie::Webhooks::Notification → named events.
class MollieWebhooksTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include MollieWebhookTestHelpers

  PAYMENT_URL = "https://api.mollie.com/v2/payments/tr_7UhSN1zuXS?embed=refunds%2Cchargebacks".freeze

  test "the notification handler is subscribed on boot" do
    assert Pay::Webhooks.delegator.listening?("mollie.notification")
  end

  test "mollie.notification and mollie.payment events don't overlap" do
    received = []
    subscriber = Pay::Webhooks.configure { |events| events.subscribe "mollie.payment.paid", ->(event) { received << event } }

    notification_listeners = ActiveSupport::Notifications.notifier.listeners_for("pay.mollie.notification")
    %w[paid failed expired canceled pending open refunded charged_back].each do |state|
      payment_listeners = ActiveSupport::Notifications.notifier.listeners_for("pay.mollie.payment.#{state}")
      assert_empty notification_listeners & payment_listeners, "mollie.notification and mollie.payment.#{state} share a listener"
    end

    # A notification for an id pay-mollie ignores reaches the handler but no mollie.payment subscriber
    Pay::Webhooks.instrument(type: "mollie.notification", event: {"id" => "re_4qqhO89gsT"})
    assert_empty received
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  test "a webhook is fetched in the background and reaches an app subscriber" do
    stub = stub_request(:get, PAYMENT_URL).to_return(
      status: 200, body: mollie_json(:payment).to_json, headers: {"Content-Type" => "application/hal+json"}
    )
    received = []
    subscriber = Pay::Webhooks.configure { |events| events.subscribe "mollie.payment.paid", ->(payment) { received << payment } }

    post "/pay/webhooks/mollie?token=test_webhook_token", params: {id: "tr_7UhSN1zuXS"}
    assert_response :ok
    assert_not_requested stub

    record_webhook_hooks { perform_enqueued_jobs }

    assert_requested stub, times: 1
    assert_equal ["tr_7UhSN1zuXS"], received.map(&:id)
    assert_instance_of ::Mollie::Payment, received.first
    assert_equal 0, Pay::Webhook.count, "a processed webhook is removed"
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  test "the same webhook delivered twice is handled twice without side effects" do
    stub_request(:get, PAYMENT_URL).to_return(
      status: 200, body: mollie_json(:payment).to_json, headers: {"Content-Type" => "application/hal+json"}
    )

    2.times { post "/pay/webhooks/mollie?token=test_webhook_token", params: {id: "tr_7UhSN1zuXS"} }
    calls = record_webhook_hooks { perform_enqueued_jobs }

    assert_equal 0, Pay::Webhook.count
    assert_equal 2, calls[:charge_sync].size
    assert_equal calls[:charge_sync].first.first, calls[:charge_sync].last.first, "both deliveries sync the same payment"
  end

  test "a failed job keeps the webhook so it can be retried" do
    stub_request(:get, PAYMENT_URL).to_return(
      status: 500, body: {status: 500, title: "Internal Server Error", detail: "Oops"}.to_json, headers: {"Content-Type" => "application/hal+json"}
    )

    post "/pay/webhooks/mollie?token=test_webhook_token", params: {id: "tr_7UhSN1zuXS"}

    assert_raises(Pay::Mollie::Error) { record_webhook_hooks { perform_enqueued_jobs } }
    assert_equal 1, Pay::Webhook.count
  end

  test "a payment Mollie doesn't know is dropped" do
    stub_request(:get, PAYMENT_URL).to_return(
      status: 404, body: {status: 404, title: "Not Found", detail: "No payment exists with token tr_7UhSN1zuXS."}.to_json, headers: {"Content-Type" => "application/hal+json"}
    )

    post "/pay/webhooks/mollie?token=test_webhook_token", params: {id: "tr_7UhSN1zuXS"}
    record_webhook_hooks { perform_enqueued_jobs }

    assert_equal 0, Pay::Webhook.count
  end
end
