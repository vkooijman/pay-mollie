require "test_helper"

# A subscription checkout finished by the webhook and by the customer's return, through the real
# webhook dispatcher ([pay-mollie] 2) and Pay.sync ([pay-mollie] 7).
class MollieSubscriptionCheckoutTest < ActiveSupport::TestCase
  include MollieCheckoutTestHelpers

  WEBHOOK_PAYMENT_PATH = "payments/tr_7UhSN1zuXS?embed=refunds%2Cchargebacks".freeze

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
    stub_complete_subscription_checkout
  end

  test "the paid webhook creates the subscription and the return finds it" do
    stub_webhook_payment(mollie_json(:payment))
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment, query: PAYMENT_WITH_REFUNDS)

    deliver_webhook
    subscription = @pay_customer.subscriptions.sole

    assert_equal subscription, Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")
    assert_requested(:post, SUBSCRIPTIONS_URL, times: 1)
    assert_equal subscription, @pay_customer.charges.sole.subscription
    assert_equal "mdt_h3gAaD5zP", @pay_customer.default_payment_method.processor_id
  end

  test "the return creates the subscription and the late webhook doesn't create another" do
    stub_webhook_payment(mollie_json(:payment))
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment, query: PAYMENT_WITH_REFUNDS)

    subscription = Pay.sync(mollie_payment_id: "tr_7UhSN1zuXS")
    deliver_webhook

    assert_equal [subscription], @pay_customer.subscriptions.to_a
    assert_requested(:post, SUBSCRIPTIONS_URL, times: 1)
    assert_equal subscription, @pay_customer.charges.sole.subscription
  end

  test "a refund webhook after the checkout keeps the charge linked to the subscription" do
    stub_webhook_payment(mollie_json(:payment))
    deliver_webhook
    subscription = @pay_customer.subscriptions.sole
    assert_equal subscription, @pay_customer.charges.sole.subscription

    # Mollie calls the payment's webhook again for the refund; the payment is still paid and,
    # being a first payment, has no subscription id or pay_subscription_id of its own
    stub_webhook_payment(mollie_json(:payment, amountRefunded: {value: "19.99", currency: "EUR"}, amountRemaining: {value: "0.00", currency: "EUR"}))
    deliver_webhook

    charge = @pay_customer.charges.sole
    assert_equal 19_99, charge.amount_refunded
    assert_equal subscription, charge.subscription
    assert_requested(:post, SUBSCRIPTIONS_URL, times: 1)
  end

  private

  def stub_webhook_payment(json)
    stub_request(:get, "#{MOLLIE_API}/#{WEBHOOK_PAYMENT_PATH}")
      .to_return(status: 200, body: json.to_json, headers: {"Content-Type" => "application/hal+json"})
  end

  def deliver_webhook
    Pay::Mollie::Webhooks::Notification.new.call({"id" => "tr_7UhSN1zuXS"})
  end
end
