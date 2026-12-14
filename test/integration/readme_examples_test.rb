require "test_helper"

# The examples in the README's "Testing your app" section, run as written.
class ReadmeExamplesTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  test "simulating a webhook with the token in the form body" do
    stub = stub_request(:get, "https://api.mollie.com/v2/payments/tr_7UhSN1zuXS?embed=refunds%2Cchargebacks")
      .to_return(body: file_fixture("mollie/payment.json").read, headers: {"Content-Type" => "application/hal+json"})
    received = []
    subscriber = Pay::Webhooks.configure { |events| events.subscribe "mollie.payment.paid", ->(payment) { received << payment.id } }

    post "/pay/webhooks/mollie", params: {id: "tr_7UhSN1zuXS", token: ENV["MOLLIE_WEBHOOK_TOKEN"]}
    assert_response :ok
    perform_enqueued_jobs

    assert_requested stub
    assert_equal ["tr_7UhSN1zuXS"], received
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  test "testing a subscriber directly with Pay::Webhooks.instrument" do
    received = []
    subscriber = Pay::Webhooks.configure { |events| events.subscribe "mollie.payment.paid", ->(payment) { received << payment.id } }

    Pay::Webhooks.instrument(type: "mollie.payment.paid", event: ::Mollie::Payment.new(id: "tr_test", status: "paid"))

    assert_equal ["tr_test"], received
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
