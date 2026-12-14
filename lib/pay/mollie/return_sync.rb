module Pay
  module Mollie
    # Teaches `Pay.sync(params)` about Mollie's return URL: when the params carry
    # `mollie_payment_id` (added by `Customer#checkout` to the redirect URL), the payment is
    # synced with {Pay::Mollie.sync_from_params}; otherwise Pay's own handlers run.
    #
    # Pay 13 keeps its handlers in a frozen `Pay::SYNC_HANDLERS`, so this module is prepended onto
    # `Pay.singleton_class` instead. Apps that call `Pay.sync(params)` on their checkout return
    # page (such as Jumpstart Pro's `Checkout::ReturnsController`) work unchanged.
    # @api private
    module ReturnSync
      # The query parameter Mollie's redirect URL carries
      PARAM = "mollie_payment_id".freeze

      # What a Mollie payment id looks like. Anything else is ignored without calling Mollie:
      # mollie-api-ruby puts the id into the request path as it is.
      PAYMENT_ID = /\Atr_[A-Za-z0-9]+\z/

      # `Pay.sync(params)`: Mollie first when `params[:mollie_payment_id]` is present.
      #
      # @param params [ActionController::Parameters, Hash]
      # @return [Object, nil] see {Pay::Mollie.sync_from_params}, or what Pay's handlers return
      def sync(params)
        ReturnSync.payment_id_param(params).nil? ? super : Pay::Mollie.sync_from_params(params)
      end

      # The raw `mollie_payment_id` param (Symbol or String key), or nil.
      #
      # @api private
      # @return [Object, nil]
      def self.payment_id_param(params)
        return unless params.respond_to?(:[])

        value = params[PARAM.to_sym]
        value = params[PARAM] if value.nil? && params.is_a?(Hash)
        value
      end
    end

    # Syncs the payment a customer returns from Mollie's hosted checkout with, named by
    # `params[:mollie_payment_id]`. `Pay.sync(params)` calls it; it is safe to run twice and
    # races safely with the payment's webhook.
    #
    # The payment is fetched from Mollie, and nothing happens unless it belongs to a Pay customer:
    # the id in the URL can be tampered with, so everything that follows only ever touches the
    # payment's own customer, never the current user's.
    #
    # - **paid**: the checkout is finished with {Pay::Mollie.complete_checkout}, and its result is
    #   returned: the `Pay::Mollie::Subscription` of a subscription checkout, or what a setup
    #   checkout's handler returns. A paid payment that isn't a checkout returns its
    #   `Pay::Mollie::Charge` (or the payment, when it has none, such as €0.00 payments).
    # - **open, pending, authorized, failed, canceled or expired**: the `::Mollie::Payment`
    #   itself, so the app can show "processing" or "failed" from its `status`.
    #
    # @example On the checkout return page
    #   result = Pay::Mollie.sync_from_params(params)
    #   case result
    #   when Pay::Subscription then redirect_to dashboard_path, notice: "Subscribed"
    #   when ::Mollie::Payment then redirect_to pricing_path, alert: "Payment #{result.status}"
    #   end
    #
    # @param params [ActionController::Parameters, Hash] with `mollie_payment_id`
    # @return [Pay::Mollie::Subscription, Pay::Mollie::PaymentMethod, Pay::Mollie::Charge,
    #   ::Mollie::Payment, nil] nil when the id is missing or malformed, Mollie doesn't know the
    #   payment, or the payment's customer isn't a Pay customer
    # @raise [Pay::Mollie::Error] when Mollie can't be reached or completing the checkout fails
    def self.sync_from_params(params)
      payment_id = ReturnSync.payment_id_param(params)
      unless payment_id.is_a?(String) && payment_id.match?(ReturnSync::PAYMENT_ID)
        Rails.logger.info "[Pay] Ignoring Mollie return with mollie_payment_id #{payment_id.inspect}: not a payment id" unless payment_id.nil?
        return
      end

      payment = ::Mollie::Payment.get(payment_id, embed: "refunds")
      unless payment.customer_id.present? && Pay::Customer.exists?(processor: "mollie", processor_id: payment.customer_id)
        Rails.logger.info "[Pay] Ignoring Mollie return for #{payment_id}: its customer isn't a Pay customer"
        return
      end

      return payment unless payment.paid?

      complete_checkout(payment) || Pay::Mollie::Charge.sync(payment.id, object: payment) || payment
    rescue ::Mollie::ResourceNotFoundError
      Rails.logger.info "[Pay] Ignoring Mollie return for #{payment_id}: Mollie doesn't know the payment"
      nil
    rescue ::Mollie::Exception => e
      raise Pay::Mollie::Error, e
    end
  end
end

Pay.singleton_class.prepend(Pay::Mollie::ReturnSync)
