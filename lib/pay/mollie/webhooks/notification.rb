module Pay
  module Mollie
    module Webhooks
      # Handles a stored Mollie webhook (`mollie.notification`) in the background.
      #
      # Mollie's classic webhooks only carry an id (`tr_…`) and are not signed, so this fetches the
      # payment from Mollie and trusts only that. It then brings Pay up to date (charge, checkout,
      # subscription, failed or paid renewal, payment method) and fires named events apps can
      # subscribe to:
      #
      # - `mollie.payment.<status>` for the payment's current status, one of {STATUSES}. Fired on
      #   every notification, so also again when a refund or chargeback triggers the webhook of a
      #   payment that is still `paid`.
      # - `mollie.payment.refunded` when the refunded amount changed, and
      #   `mollie.payment.charged_back` when the charged-back amount changed. "Changed" means
      #   Mollie's `amount_refunded` / `amount_charged_back` differs from the local Pay charge's
      #   `amount_refunded` / `data["amount_charged_back"]`, read before the charge is synced.
      #   Without a local charge, any amount above zero counts as a change.
      # - `mollie.subscription.past_due`, fired by {Pay::Mollie.handle_failed_payment} with the Pay
      #   subscription, once per failed renewal payment.
      #
      # The event payload is the `::Mollie::Payment`, fetched with its refunds and chargebacks
      # embedded. Mollie can call a webhook more than once and calls it again for each refund and
      # chargeback, so every step is safe to run twice, and subscribers should be too.
      #
      # @example Subscribing to a named event
      #   Pay::Webhooks.configure do |events|
      #     events.subscribe "mollie.payment.paid", ->(payment) { Rails.logger.info(payment.id) }
      #   end
      class Notification
        # Payment statuses that fire a `mollie.payment.<status>` event
        STATUSES = %w[open pending paid failed expired canceled].freeze

        # Handles one stored notification.
        #
        # A payment Mollie doesn't know (404) is logged and ignored, so the job succeeds. Every other
        # error is raised, so Active Job can retry and the `Pay::Webhook` row is kept.
        #
        # @param event [Hash] the stored webhook event, `{"id" => "tr_…"}`
        # @return [void]
        # @raise [Pay::Mollie::Error] when Mollie can't be reached or answers with an error
        def call(event)
          id = event.to_h.stringify_keys["id"].to_s
          unless id.start_with?("tr_")
            Rails.logger.info "[Pay] Ignoring Mollie notification for #{id.inspect}: only payments (tr_…) are handled"
            return
          end

          payment = fetch_payment(id)
          # Compared before the charge is synced, which updates the local amounts
          charge = Pay::Charge.find_by_processor_and_id("mollie", payment.id)
          refunded = amount_changed?(payment.amount_refunded, charge&.amount_refunded)
          charged_back = amount_changed?(payment.amount_charged_back, charge&.data&.dig("amount_charged_back"))

          sync(payment)

          instrument("mollie.payment.#{payment.status}", payment) if STATUSES.include?(payment.status)
          instrument("mollie.payment.refunded", payment) if refunded
          instrument("mollie.payment.charged_back", payment) if charged_back
        rescue ::Mollie::ResourceNotFoundError => e
          log_not_found(id, e)
        rescue Pay::Mollie::Error => e
          raise unless e.not_found?
          log_not_found(id, e)
        end

        private

        def fetch_payment(id)
          ::Mollie::Payment.get(id, embed: "refunds,chargebacks")
        rescue ::Mollie::ResourceNotFoundError
          raise
        rescue ::Mollie::Exception => e
          raise Pay::Mollie::Error, e
        end

        # Routes the payment to the sync methods. Methods from other issues are called only once
        # they exist, so this works while pay-mollie is built up.
        def sync(payment)
          call_if_defined(Pay::Mollie::Charge, :sync, payment.id, object: payment)

          if payment.paid? && payment.metadata&.pay_checkout.present?
            call_if_defined(Pay::Mollie, :complete_checkout, payment)
          end

          if payment.subscription_id.present?
            call_if_defined(Pay::Mollie::Subscription, :sync, payment.subscription_id, customer_id: payment.customer_id)
          end

          # After the subscription sync: sync keeps `past_due` while a failed renewal is recorded,
          # and these handlers set or clear it (see Pay::Mollie::Renewals)
          if payment.sequence_type == ::Mollie::Payment::RECURRINGTYPE_RECURRING && subscription_payment?(payment)
            if payment.failed?
              call_if_defined(Pay::Mollie, :handle_failed_payment, payment)
            elsif payment.paid?
              call_if_defined(Pay::Mollie, :handle_paid_payment, payment)
            end
          end

          if payment.mandate_id.present? && payment.sequence_type == ::Mollie::Payment::RECURRINGTYPE_FIRST
            call_if_defined(Pay::Mollie::PaymentMethod, :sync, payment.mandate_id, customer_id: payment.customer_id)
          end
        end

        def subscription_payment?(payment)
          payment.subscription_id.present? || payment.metadata&.pay_subscription_id.present?
        end

        def call_if_defined(receiver, method, *args, **kwargs)
          receiver.public_send(method, *args, **kwargs) if receiver.respond_to?(method)
        end

        def instrument(type, payment)
          Pay::Webhooks.instrument(type: type, event: payment)
        end

        # Whether Mollie's amount differs from the local one (in subunits; nil counts as zero)
        def amount_changed?(mollie_amount, local_subunits)
          Pay::Mollie::Amount.to_subunits(mollie_amount).to_i != local_subunits.to_i
        end

        def log_not_found(id, error)
          Rails.logger.warn "[Pay] Ignoring Mollie notification for #{id}: #{error.message}"
        end
      end
    end
  end
end
