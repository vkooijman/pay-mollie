# Stubs for finishing a subscription checkout ([pay-mollie] 7): what
# Pay::Mollie::Customer#complete_subscription_checkout asks Mollie for.
module MollieCheckoutTestHelpers
  SUBSCRIPTIONS_URL = "https://api.mollie.com/v2/customers/cst_8wmqcHMN4U/subscriptions".freeze
  MANDATE_URL = "https://api.mollie.com/v2/customers/cst_8wmqcHMN4U/mandates/mdt_h3gAaD5zP".freeze

  # Stubs the mandate of payment.json, an empty subscription list (for a unique description),
  # creating the subscription (the response echoes the request's amount, start date and
  # metadata, like Mollie) and adding pay_subscription_id to its metadata.
  #
  # @param delay [Numeric] seconds the create call takes, to widen race windows in thread tests
  def stub_complete_subscription_checkout(delay: 0)
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/mandates/mdt_h3gAaD5zP", fixture: :mandate)
    stub_mollie(:get, "customers/cst_8wmqcHMN4U/subscriptions", query: {limit: "250"},
      response: {"count" => 0, "_embedded" => {"subscriptions" => []}, "_links" => {}})

    created = nil
    stub_request(:post, SUBSCRIPTIONS_URL).to_return do |request|
      sleep delay if delay.positive?
      body = JSON.parse(request.body)
      created = mollie_json(:subscription).merge(body.slice("amount", "interval", "description", "mandateId", "metadata"))
        .merge("startDate" => body["startDate"], "nextPaymentDate" => body["startDate"])
      {status: 201, body: created.to_json, headers: {"Content-Type" => "application/hal+json"}}
    end
    stub_request(:patch, "#{SUBSCRIPTIONS_URL}/sub_rVKGtNd6s3").to_return do |request|
      body = created.merge("metadata" => JSON.parse(request.body)["metadata"])
      {status: 200, body: body.to_json, headers: {"Content-Type" => "application/hal+json"}}
    end
  end

  # The body of the one create-subscription request
  def created_subscription_body
    body = nil
    assert_requested(:post, SUBSCRIPTIONS_URL, times: 1) { |request| body = JSON.parse(request.body) }
    body
  end
end
