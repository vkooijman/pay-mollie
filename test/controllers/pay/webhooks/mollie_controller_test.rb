require "test_helper"

class Pay::Webhooks::MollieControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  WEBHOOK_PATH = "/pay/webhooks/mollie".freeze

  test "a valid token and payment id store the notification and enqueue it" do
    assert_difference -> { Pay::Webhook.count }, 1 do
      post_webhook id: "tr_7UhSN1zuXS"
    end

    assert_response :ok
    webhook = Pay::Webhook.last
    assert_equal "mollie", webhook.processor
    assert_equal "notification", webhook.event_type
    assert_equal({"id" => "tr_7UhSN1zuXS"}, webhook.event)
    assert_enqueued_with job: Pay::Webhooks::ProcessJob, args: [webhook]
  end

  test "the request makes no Mollie API call" do
    post_webhook id: "tr_7UhSN1zuXS"

    assert_response :ok
    assert_not_requested :any, /api\.mollie\.com/
  end

  test "the token is filtered from the logged path and params" do
    post_webhook id: "tr_7UhSN1zuXS"

    assert_not_includes request.filtered_path, "test_webhook_token"
    assert_equal "[FILTERED]", request.filtered_parameters["token"]
  end

  test "a wrong token is rejected" do
    assert_no_webhook_stored { post_webhook id: "tr_7UhSN1zuXS", token: "wrong" }
    assert_response :bad_request
  end

  test "a token that only shares a prefix with the real one is rejected" do
    assert_no_webhook_stored { post_webhook id: "tr_7UhSN1zuXS", token: "test_webhook_token_and_more" }
    assert_response :bad_request
  end

  test "a missing token is rejected" do
    assert_no_webhook_stored { post WEBHOOK_PATH, params: {id: "tr_7UhSN1zuXS"} }
    assert_response :bad_request
  end

  test "a token that is not a string is rejected" do
    assert_no_webhook_stored { post "#{WEBHOOK_PATH}?token[]=test_webhook_token", params: {id: "tr_7UhSN1zuXS"} }
    assert_response :bad_request
  end

  test "every call is rejected when no webhook token is configured" do
    [nil, ""].each do |configured|
      Pay::Mollie.stub(:webhook_token, configured) do
        assert_no_webhook_stored { post "#{WEBHOOK_PATH}?token=", params: {id: "tr_7UhSN1zuXS"} }
        assert_response :bad_request

        assert_no_webhook_stored { post_webhook id: "tr_7UhSN1zuXS" }
        assert_response :bad_request
      end
    end
  end

  test "a malformed id is rejected" do
    ["", "tr_", "tr_abc-def", "tr_abc\n", " tr_abc", "TR_abc", "sub_rVKGtNd6s3", "cst_8wmqcHMN4U", "abc"].each do |id|
      assert_no_webhook_stored { post_webhook id: id }
      assert_response :bad_request, "id #{id.inspect} should be rejected"
    end
  end

  test "a missing or non-string id is rejected" do
    assert_no_webhook_stored { post "#{WEBHOOK_PATH}?token=test_webhook_token" }
    assert_response :bad_request

    assert_no_webhook_stored { post "#{WEBHOOK_PATH}?token=test_webhook_token", params: {id: ["tr_7UhSN1zuXS"]} }
    assert_response :bad_request
  end

  test "refund and chargeback ids are acknowledged but not stored" do
    %w[re_4qqhO89gsT chb_n9z0tp].each do |id|
      assert_no_webhook_stored { post_webhook id: id }
      assert_response :ok, "id #{id} should be acknowledged"
    end
  end

  private

  # Mollie posts the id form-encoded; the token is in the webhook URL's query string.
  def post_webhook(id:, token: "test_webhook_token")
    post "#{WEBHOOK_PATH}?#{{token: token}.to_query}", params: {id: id}
  end

  def assert_no_webhook_stored(&block)
    assert_no_difference(-> { Pay::Webhook.count }) do
      assert_no_enqueued_jobs(only: Pay::Webhooks::ProcessJob, &block)
    end
  end
end
