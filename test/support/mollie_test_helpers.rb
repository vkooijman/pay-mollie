# Helpers for building Mollie API objects and stubbing Mollie's API in tests.
#
# JSON fixtures live in test/fixtures/files/mollie/<name>.json and hold Mollie API responses
# exactly as Mollie sends them (camelCase keys).
module MollieTestHelpers
  MOLLIE_API = "https://api.mollie.com/v2".freeze
  # The query of a payment fetched for a charge (Pay::Mollie::Charge.refunded_amount needs its refunds)
  PAYMENT_WITH_REFUNDS = {embed: "refunds"}.freeze

  # The parsed JSON of a Mollie fixture, with overrides deep-merged in (camelCase or snake_case keys).
  #
  # @example
  #   mollie_json(:payment, status: "failed", details: {cardNumber: "1234"})
  def mollie_json(name, **overrides)
    json = JSON.parse(file_fixture("mollie/#{name}.json").read)
    json.deep_merge(overrides.deep_stringify_keys.deep_transform_keys { |key| key.camelize(:lower) })
  end

  # A mollie-api-ruby object built from a fixture, the same way the client builds one from a response.
  #
  # @example
  #   payment = mollie_object(::Mollie::Payment, :payment, status: "paid")
  def mollie_object(klass, name, **overrides)
    klass.new(::Mollie::Util.nested_underscore_keys(mollie_json(name, **overrides)))
  end

  # Stubs a Mollie API call with WebMock and returns the stub, so tests can assert it was requested.
  #
  # @example
  #   stub = stub_mollie(:get, "customers/cst_8wmqcHMN4U", fixture: :customer)
  #   stub = stub_mollie(:patch, "payments/tr_x", body: {redirectUrl: "…"}, fixture: :payment)
  #   assert_requested stub
  def stub_mollie(method, path, fixture: nil, response: nil, status: 200, body: nil, query: nil)
    response ||= fixture ? mollie_json(fixture) : {}
    request = stub_request(method, "#{MOLLIE_API}/#{path}")
    request = request.with(query: query) if query
    request = request.with(body: hash_including(body.deep_stringify_keys)) if body
    request.to_return(status: status, body: response.to_json, headers: {"Content-Type" => "application/hal+json"})
  end

  # Stubs a Mollie API error response.
  #
  # Payments that become charges are fetched with their refunds embedded: stub them with
  # `query: PAYMENT_WITH_REFUNDS`.
  def stub_mollie_error(method, path, status:, title: "Error", detail: "Something went wrong", field: nil, query: nil)
    request = stub_request(method, "#{MOLLIE_API}/#{path}")
    request = request.with(query: query) if query
    request.to_return(
      status: status,
      body: {status: status, title: title, detail: detail, field: field}.compact.to_json,
      headers: {"Content-Type" => "application/hal+json"}
    )
  end

  # A user with a Mollie Pay customer. Pass processor_id: nil for one not yet created at Mollie.
  def create_mollie_customer(processor_id: "cst_8wmqcHMN4U", email: "ann-#{SecureRandom.hex(4)}@example.com", name: "Ann Example")
    user = User.create!(email: email, name: name)
    user.set_payment_processor(:mollie, processor_id: processor_id)
  end

  # Asserts that a Mollie create or update request carried pay-mollie's webhook URL.
  # Use it for every payment and subscription pay-mollie creates.
  #
  # @example
  #   assert_requested(:post, "#{MOLLIE_API}/payments") { |req| assert_mollie_webhook_url(req) }
  def assert_mollie_webhook_url(request)
    body = JSON.parse(request.body)
    assert_equal Pay::Mollie.webhook_url, body["webhookUrl"], "expected the Mollie request to set webhookUrl to Pay::Mollie.webhook_url"
    true
  end
end
