require "test_helper"

class WebhookRouteTest < ActionDispatch::IntegrationTest
  test "the_mollie_webhook_route_is_mounted_under_pay" do
    assert_recognizes({controller: "pay/webhooks/mollie", action: "create"}, {path: "/pay/webhooks/mollie", method: :post})
  end

  test "the_webhook_url_points_at_the_route" do
    assert_equal "/pay/webhooks/mollie", URI.parse(Pay::Mollie.webhook_url).path
  end
end
