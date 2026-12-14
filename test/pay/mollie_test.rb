require "test_helper"

class Pay::MollieTest < ActiveSupport::TestCase
  teardown do
    Pay::Mollie.webhook_host = nil
  end

  test "enabled_when_mollie_is_an_enabled_processor" do
    assert Pay::Mollie.enabled?
  end

  test "not_enabled_when_mollie_is_not_an_enabled_processor" do
    Pay.stub(:enabled_processors, [:stripe]) do
      refute Pay::Mollie.enabled?
    end
  end

  test "enabled_raises_for_an_unsupported_mollie_api_ruby_version" do
    with_constant(::Mollie, :VERSION, "5.0.0") do
      error = assert_raises(RuntimeError) { Pay::Mollie.enabled? }
      assert_match "mollie-api-ruby", error.message
    end
  end

  test "credentials_come_from_the_environment" do
    assert_equal ENV["MOLLIE_API_KEY"], Pay::Mollie.api_key
    assert_equal "test_webhook_token", Pay::Mollie.webhook_token
  end

  test "setup_configures_the_mollie_client" do
    Pay::Mollie.setup
    assert_equal Pay::Mollie.api_key, ::Mollie::Client.instance.api_key
  end

  test "webhook_url_uses_default_url_options_and_includes_the_token" do
    assert_equal "https://example.com/pay/webhooks/mollie?token=test_webhook_token", Pay::Mollie.webhook_url
  end

  test "webhook_url_prefers_the_webhook_host_setting" do
    Pay::Mollie.webhook_host = "https://abc.trycloudflare.com"
    assert_equal "https://abc.trycloudflare.com/pay/webhooks/mollie?token=test_webhook_token", Pay::Mollie.webhook_url

    Pay::Mollie.webhook_host = "http://localhost:3000"
    assert_equal "http://localhost:3000/pay/webhooks/mollie?token=test_webhook_token", Pay::Mollie.webhook_url
  end

  test "webhook_url_requires_a_token" do
    Pay::Mollie.stub(:webhook_token, nil) do
      assert_raises(Pay::Mollie::Error) { Pay::Mollie.webhook_url }
    end
  end

  test "webhook_url_requires_a_host" do
    Rails.application.config.action_mailer.stub(:default_url_options, {}) do
      assert_raises(Pay::Mollie::Error) { Pay::Mollie.webhook_url }
    end
  end

  test "webhook_url_rejects_a_webhook_host_without_scheme" do
    Pay::Mollie.webhook_host = "example.com"
    assert_raises(Pay::Mollie::Error) { Pay::Mollie.webhook_url }
  end

  test "plan_for_combines_the_resolved_plan_with_the_quantity" do
    plan = Pay::Mollie.plan_for("basic_monthly", quantity: 3)

    assert_equal "basic_monthly", plan.processor_plan
    assert_equal 19_99, plan.amount
    assert_equal "eur", plan.currency
    assert_equal "1 month", plan.interval
    assert_equal "Basic (monthly)", plan.description
    assert_equal 3, plan.quantity
    assert_equal 59_97, plan.total_amount
    assert_equal({value: "59.97", currency: "EUR"}, plan.mollie_amount)
    assert_equal 1.month, plan.interval_duration
  end

  test "plan_for_defaults_to_a_quantity_of_one" do
    assert_equal 1, Pay::Mollie.plan_for("basic_monthly").quantity
  end

  test "plan_for_accepts_string_keys" do
    with_plan_resolver(->(_) { {"amount" => 500, "currency" => "eur", "interval" => "2 weeks", "description" => "Biweekly"} }) do
      assert_equal "2 weeks", Pay::Mollie.plan_for("x").interval
    end
  end

  test "plan_for_without_a_resolver_raises" do
    with_plan_resolver(nil) do
      error = assert_raises(Pay::Mollie::Error) { Pay::Mollie.plan_for("basic_monthly") }
      assert_match "plan_resolver", error.message
    end
  end

  test "plan_for_an_unknown_plan_raises" do
    error = assert_raises(Pay::Mollie::Error) { Pay::Mollie.plan_for("nope") }
    assert_match "nope", error.message
  end

  test "plan_for_rejects_invalid_resolver_output" do
    valid = {amount: 1000, currency: "EUR", interval: "1 month", description: "Plan"}
    invalid = {
      amount: [nil, 10.5, "1000", 0, -1],
      currency: [nil, "", "EURO"],
      interval: [nil, "1 year", "0 months", "13 months", "53 weeks", "366 days", "monthly", "1 months "],
      description: [nil, ""]
    }

    invalid.each do |key, values|
      values.each do |value|
        with_plan_resolver(->(_) { valid.merge(key => value) }) do
          assert_raises(Pay::Mollie::Error, "#{key}: #{value.inspect} should be rejected") { Pay::Mollie.plan_for("x") }
        end
      end
    end
  end

  test "plan_for_rejects_an_invalid_quantity" do
    [0, -1, nil, "abc"].each do |quantity|
      assert_raises(Pay::Mollie::Error, "quantity #{quantity.inspect}") { Pay::Mollie.plan_for("basic_monthly", quantity: quantity) }
    end
  end

  test "interval_limits" do
    %w[1\ day 365\ days 1\ week 52\ weeks 1\ month 12\ months 3\ months].each do |interval|
      assert Pay::Mollie::Interval.valid?(interval), interval
    end
    assert_equal 14.days, Pay::Mollie::Interval.parse("14 days")
    assert_equal 1.week, Pay::Mollie::Interval.parse("1 week")
    assert_equal 12.months, Pay::Mollie::Interval.parse("12 months")
    assert_raises(Pay::Mollie::Error) { Pay::Mollie::Interval.parse("1 year") }
  end

  test "error_wraps_a_mollie_request_error" do
    mollie_error = ::Mollie::RequestError.new({"status" => 422, "title" => "Unprocessable Entity", "detail" => "The amount is too low", "field" => "amount"})

    error = assert_raises(Pay::Mollie::Error) do
      raise mollie_error
    rescue ::Mollie::Exception => e
      raise Pay::Mollie::Error, e
    end

    assert_equal "422 Unprocessable Entity: The amount is too low", error.message
    assert_same mollie_error, error.cause
    assert_equal 422, error.status
    assert_equal "amount", error.field
    refute error.not_found?
    assert_kind_of Pay::Error, error
  end

  test "error_knows_a_not_found_error" do
    error = assert_raises(Pay::Mollie::Error) do
      raise ::Mollie::ResourceNotFoundError.new({"status" => 404, "title" => "Not Found", "detail" => "No customer exists with token cst_x."})
    rescue ::Mollie::Exception => e
      raise Pay::Mollie::Error, e
    end

    assert error.not_found?
    assert_equal 404, error.status
  end

  test "error_with_a_plain_message" do
    error = Pay::Mollie::Error.new("Something")
    assert_equal "Something", error.message
    assert_nil error.status
  end

  private

  def with_plan_resolver(resolver)
    original = Pay::Mollie.plan_resolver
    Pay::Mollie.plan_resolver = resolver
    yield
  ensure
    Pay::Mollie.plan_resolver = original
  end

  def with_constant(mod, name, value)
    original = mod.const_get(name)
    mod.send(:remove_const, name)
    mod.const_set(name, value)
    yield
  ensure
    mod.send(:remove_const, name)
    mod.const_set(name, original)
  end
end
