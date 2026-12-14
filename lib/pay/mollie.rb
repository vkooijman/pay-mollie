require "pay"
require "mollie"

require "pay/mollie/version"
require "pay/mollie/engine"

module Pay
  # Mollie (https://www.mollie.com) as a payment processor for Pay.
  #
  # Inside this namespace `Mollie` means `Pay::Mollie`: always write `::Mollie::…`
  # for the classes of the mollie-api-ruby gem.
  module Mollie
    autoload :Amount, "pay/mollie/amount"
    autoload :Checkout, "pay/mollie/checkout"
    autoload :Interval, "pay/mollie/interval"
    autoload :Plan, "pay/mollie/plan"
    require "pay/mollie/renewals" # required, not autoloaded: defines Pay::Mollie.handle_failed_payment
    require "pay/mollie/return_sync" # Pay.sync(params) handles mollie_payment_id

    # Handlers for Mollie's webhooks, subscribed in {Pay::Mollie.configure_webhooks}
    # @api private
    module Webhooks
      autoload :Notification, "pay/mollie/webhooks/notification"
    end

    # Raised for every error pay-mollie reports. Errors from mollie-api-ruby are wrapped in it,
    # so apps only have to rescue Pay::Error. The original error stays available as #cause.
    #
    # @example Wrapping a mollie-api-ruby error
    #   rescue ::Mollie::Exception => e
    #     raise Pay::Mollie::Error, e
    class Error < Pay::Error
      # @return [Integer, nil] the HTTP status of the wrapped Mollie API error
      def status
        cause.status.to_i if cause.respond_to?(:status) && cause.status
      end

      # @return [String, nil] the request field the wrapped Mollie API error is about
      def field
        cause.field if cause.respond_to?(:field)
      end

      # @return [Boolean] whether the wrapped Mollie API error is a 404
      def not_found?
        cause.is_a?(::Mollie::ResourceNotFoundError)
      end
    end

    # The mollie-api-ruby versions this gem works with
    # @api private
    MOLLIE_API_VERSION = "~> 4.19".freeze

    extend Pay::Env

    # @!method self.api_key
    #   The Mollie API key (`test_…` or `live_…`), from `MOLLIE_API_KEY` or the
    #   credentials (`mollie.api_key`).
    #   @return [String, nil]
    # @!method self.webhook_token
    #   The secret that authenticates Mollie's (unsigned) webhook calls. It is part of
    #   {webhook_url}. From `MOLLIE_WEBHOOK_TOKEN` or the credentials (`mollie.webhook_token`).
    #   @return [String, nil]
    credential :api_key, :webhook_token

    class << self
      # A callable that turns a `processor_plan` into the price of one unit of that plan.
      # Mollie has no plans or prices, so the app supplies them.
      #
      # The callable receives the plan id and returns a Hash with
      # `amount` (Integer, in subunits, per unit), `currency` (ISO code),
      # `interval` (Mollie's format, such as `"1 month"`) and `description`.
      #
      # @example
      #   Pay::Mollie.plan_resolver = ->(processor_plan) {
      #     plan = Plan.find_by!(mollie_id: processor_plan)
      #     {amount: plan.amount_cents, currency: "EUR", interval: "1 month", description: plan.name}
      #   }
      #
      # @return [#call, nil]
      attr_accessor :plan_resolver

      # The scheme, host and port Mollie should call webhooks on, such as
      # `"https://abc.trycloudflare.com"`. When set it takes precedence over the app's
      # `default_url_options`; useful in development, where Mollie needs a public tunnel URL.
      #
      # @return [String, nil]
      attr_accessor :webhook_host
    end

    # @return [Boolean] whether Mollie is one of `Pay.enabled_processors`
    # @raise [RuntimeError] when an unsupported mollie-api-ruby version is loaded
    def self.enabled?
      return false unless Pay.enabled_processors.include?(:mollie) && defined?(::Mollie::VERSION)

      Pay::Engine.version_matches?(required: MOLLIE_API_VERSION, current: ::Mollie::VERSION) ||
        raise("[Pay] mollie-api-ruby gem must be version #{MOLLIE_API_VERSION}")
    end

    # Configures mollie-api-ruby with {api_key}. Runs on boot and on every code reload.
    #
    # mollie-api-ruby keeps one client per thread, created from this configuration on first use;
    # the current thread's client is reset so it picks up the key too.
    #
    # @return [void]
    # @api private
    def self.setup
      ::Mollie::Client.configure { |config| config.api_key = api_key }
      Thread.current["MOLLIE_CLIENT"] = nil
    end

    # Subscribes pay-mollie's webhook handlers to Pay's webhook events. Runs once on boot.
    #
    # Mollie sends one kind of webhook, stored as a `mollie.notification` event; its handler fires
    # the named `mollie.payment.*` events. Pay subscribes by prefix (`^pay\.mollie\.notification`),
    # so the two never overlap.
    #
    # @return [void]
    # @api private
    def self.configure_webhooks
      Pay::Webhooks.configure do |events|
        events.subscribe "mollie.notification", Pay::Mollie::Webhooks::Notification.new
      end
    end

    # The URL Mollie calls for every payment and subscription pay-mollie creates, including the
    # secret {webhook_token}. Pass it as `webhook_url:` on every Mollie object that takes one.
    #
    # The host comes from {webhook_host} when set, otherwise from the app's
    # `default_url_options` (Action Mailer's, then the router's).
    #
    # @return [String] such as `"https://example.com/pay/webhooks/mollie?token=…"`
    # @raise [Pay::Mollie::Error] when no webhook token or no host is configured
    def self.webhook_url
      token = webhook_token
      raise Error, "Set a Mollie webhook token (MOLLIE_WEBHOOK_TOKEN or credentials mollie.webhook_token)" if token.blank?

      url_options = webhook_url_options
      raise Error, "Set Pay::Mollie.webhook_host or default_url_options[:host] to build Mollie's webhook URL" if url_options[:host].blank?

      # `pay` is the helper for wherever Pay::Engine is mounted, so the path includes its mount point.
      mounted_routes = Class.new { include Rails.application.routes.mounted_helpers }.new
      mounted_routes.pay.webhooks_mollie_url(**url_options, token: token)
    end

    # Resolves a plan through {plan_resolver} and checks the result.
    #
    # @param processor_plan [String] the plan id stored in `Pay::Subscription#processor_plan`
    # @param quantity [Integer] number of units (seats); at least 1
    # @return [Pay::Mollie::Plan]
    # @raise [Pay::Mollie::Error] when no resolver is set or it returns something invalid
    def self.plan_for(processor_plan, quantity: 1)
      raise Error, "Set Pay::Mollie.plan_resolver to turn plan ids into Mollie amounts and intervals" unless plan_resolver.respond_to?(:call)
      raise Error, "Plan id can't be blank" if processor_plan.blank?

      attributes = plan_resolver.call(processor_plan)
      raise Error, "Pay::Mollie.plan_resolver returned nothing for plan #{processor_plan.inspect}" if attributes.nil?

      Plan.build(processor_plan, attributes, quantity: quantity)
    end

    # Finishes a paid hosted checkout: the shared entry point of the webhook dispatcher and of the
    # return sync (`Pay.sync(params)`), whichever comes first. Safe to run twice.
    #
    # Does nothing unless the payment is paid, carries `metadata.pay_checkout` and belongs to a
    # Pay customer. Otherwise hands over by `pay_checkout`:
    # `"subscription"` → {Pay::Mollie::Customer#complete_subscription_checkout},
    # `"setup"` → {Pay::Mollie::Customer#complete_setup_checkout}.
    #
    # @param payment [::Mollie::Payment] a first payment created by `Customer#checkout`
    # @return [Pay::Mollie::Subscription, Pay::Mollie::PaymentMethod, nil] what the handler returns
    # @raise [Pay::Mollie::Error]
    # @api private
    def self.complete_checkout(payment)
      kind = payment.metadata.try(:pay_checkout).to_s
      return unless payment.paid? && kind.present?

      pay_customer = Pay::Customer.find_by(processor: "mollie", processor_id: payment.customer_id) if payment.customer_id.present?
      return unless pay_customer

      handler = {"subscription" => :complete_subscription_checkout, "setup" => :complete_setup_checkout}[kind]
      if handler.nil?
        Rails.logger.info "[Pay] Not completing Mollie checkout #{payment.id}: pay_checkout #{kind.inspect} isn't handled"
        return
      end

      pay_customer.public_send(handler, payment)
    end

    # Adds `mollie_payment_id=<payment_id>` to a URL's query, keeping what is there.
    #
    # @api private
    # @param url [String]
    # @param payment_id [String] `tr_…`
    # @return [String]
    def self.url_with_payment_id(url, payment_id)
      uri = URI.parse(url)
      query = URI.decode_www_form(uri.query.to_s).reject { |pair| pair.first == "mollie_payment_id" }
      uri.query = URI.encode_www_form(query + [["mollie_payment_id", payment_id]])
      uri.to_s
    end

    # @api private
    def self.webhook_url_options
      if webhook_host.present?
        uri = URI.parse(webhook_host)
        raise Error, "Pay::Mollie.webhook_host must be a URL such as https://example.com, got #{webhook_host.inspect}" if uri.host.blank?

        {protocol: uri.scheme, host: uri.host, port: uri.port}
      else
        options = Rails.application.config.action_mailer.default_url_options.presence ||
          Rails.application.routes.default_url_options
        options.to_h.symbolize_keys.slice(:protocol, :host, :port)
      end
    end
    private_class_method :webhook_url_options
  end
end
