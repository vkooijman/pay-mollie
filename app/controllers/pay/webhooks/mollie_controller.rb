module Pay
  module Webhooks
    # Receives Mollie's classic webhooks: a form-encoded POST of `id=tr_…` to the `webhookUrl` of a
    # payment or subscription, which pay-mollie sets to {Pay::Mollie.webhook_url}.
    #
    # Mollie doesn't sign these calls, so the request is authenticated by the secret `token` in the
    # URL's query string, and the id is never trusted for more than "something changed": the
    # background handler (Pay::Mollie::Webhooks::Notification) fetches the payment from Mollie.
    # This controller makes no Mollie API call; it stores the event (`Pay::Webhook`, event type
    # `notification`) and enqueues Pay::Webhooks::ProcessJob, well within Mollie's 15 second timeout.
    #
    # Responses:
    # - 400 when the token is missing or wrong, no token is configured, or the id is malformed;
    # - 200 for a refund or chargeback id (`re_…`, `chb_…`), which pay-mollie doesn't handle in v1:
    #   logged and not stored, so Mollie stops retrying;
    # - 200 for a payment id, after storing and enqueuing it.
    # @api private
    class MollieController < BaseController
      # Ids Mollie can post: payments, refunds and chargebacks
      ID_FORMAT = /\A(tr|re|chb)_[A-Za-z0-9]+\z/

      private

      def verified_event
        raise Pay::Mollie::Error, "Cannot verify Mollie webhooks without a webhook token" if Pay::Mollie.webhook_token.blank?
        raise Pay::Mollie::Error, "Invalid Mollie webhook token" unless valid_token?(params[:token])

        id = params[:id]
        raise Pay::Mollie::Error, "Invalid Mollie webhook id" unless id.is_a?(String) && ID_FORMAT.match?(id)

        {"id" => id}
      end

      def event_type(event)
        "notification"
      end

      # Only payments (`tr_…`) are handled in v1
      def queue?(event)
        return true if event["id"].start_with?("tr_")

        logger.info "[Pay] Ignoring Mollie webhook for #{event["id"]}: only payments are handled"
        false
      end

      def valid_token?(token)
        token.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(token, Pay::Mollie.webhook_token.to_s)
      end

      def invalid_signature(error)
        logger.warn "[Pay] Rejected Mollie webhook: #{error.message}"
        super()
      end
    end
  end
end
