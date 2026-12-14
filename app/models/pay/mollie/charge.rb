module Pay
  module Mollie
    # A paid Mollie payment. `processor_id` is the Mollie payment id (`tr_…`).
    #
    # Only paid payments become charges: Pay treats every saved charge as money received. Refunds
    # and chargebacks keep a payment paid, so they update its charge (`amount_refunded`,
    # {#amount_charged_back}) instead of removing it.
    class Charge < Pay::Charge
      extend Pay::Sync

      # Mollie payment methods stored under Pay's name for them; others keep Mollie's name.
      PAYMENT_METHOD_TYPES = {"creditcard" => "card"}.freeze

      # @!attribute [rw] amount_charged_back
      #   The amount taken back through chargebacks, in subunits (0 when there are none).
      #   @return [Integer, nil]
      store_accessor :data, :amount_charged_back

      # Creates or updates the charge for a Mollie payment.
      #
      # Returns nil, and changes nothing, when the payment isn't paid (open, pending, authorized,
      # failed, expired, canceled), when its amount is zero (a €0.00 first payment that only adds
      # a card), or when its customer isn't a Pay customer. A paid payment that was later refunded
      # or charged back is still synced.
      #
      # The receipt email goes out when the charge is first created (through
      # `Pay::Charge#send_receipt`, which checks `Pay.send_email?(:receipt, charge)` and sends at
      # most once), never on a later sync, so syncing a payment again is safe.
      #
      # @param payment_id [String] the Mollie payment id (`tr_…`)
      # @param object [::Mollie::Payment, nil] the payment, when the caller has already fetched it
      # @return [Pay::Mollie::Charge, nil]
      # @raise [Pay::Mollie::Error] when fetching the payment fails
      def self.sync(payment_id, object: nil)
        sync_with_retries do
          payment = object || ::Mollie::Payment.get(payment_id)
          return if payment.paid_at.blank?

          amount = Amount.to_subunits(payment.amount).to_i
          return unless amount.positive?
          return unless (pay_customer = find_pay_customer(payment.customer_id))

          pay_charge = find_by(customer: pay_customer, processor_id: payment.id)
          payment_method_type = PAYMENT_METHOD_TYPES.fetch(payment.method.to_s, payment.method)
          attrs = {
            amount: amount,
            amount_refunded: Amount.to_subunits(payment.amount_refunded).to_i,
            amount_charged_back: Amount.to_subunits(payment.amount_charged_back).to_i,
            created_at: payment.paid_at,
            currency: payment.amount.currency.to_s.downcase,
            metadata: payment.attributes["metadata"],
            object: payment.attributes,
            payment_method_type: payment_method_type,
            subscription: subscription_for(payment, pay_customer, pay_charge)
          }

          if payment_method_type == "card"
            # Mollie leaves cardLabel empty for brands it doesn't know, and Pay's charged_to needs one
            attrs[:brand] = payment.details&.card_label.presence || "Card"
            attrs[:last4] = payment.details&.card_number.to_s
          end

          if pay_charge
            pay_charge.with_lock { pay_charge.update!(attrs) }
            pay_charge
          else
            create!(attrs.merge(customer: pay_customer, processor_id: payment.id)).tap(&:send_receipt)
          end
        end
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # The Pay subscription a payment belongs to; only one of this customer's.
      #
      # - [pay-mollie] 5's `Pay::Mollie::Subscription.find_for_payment` (Mollie's `subscriptionId`,
      #   then `metadata.pay_subscription_id`) finds it for the payments a subscription generates;
      # - a subscription checkout's first payment has neither, so it is found by
      #   `data["mollie_first_payment_id"]` (set by [pay-mollie] 7's checkout);
      # - otherwise the charge keeps the subscription it is linked to, so syncing again (for
      #   example on a refund's webhook) never unlinks it.
      #
      # @api private
      def self.subscription_for(payment, pay_customer, pay_charge)
        subscription = Pay::Mollie::Subscription.find_for_payment(payment)
        subscription = nil unless subscription&.customer_id == pay_customer.id

        if subscription.nil? && payment.sequence_type == ::Mollie::Payment::RECURRINGTYPE_FIRST
          subscription = pay_customer.subscription_for_first_payment(payment.id)
        end

        subscription || pay_charge&.subscription
      end
      private_class_method :subscription_for

      # Fetches the payment from Mollie.
      #
      # @return [::Mollie::Payment]
      # @raise [Pay::Mollie::Error]
      def api_record
        ::Mollie::Payment.get(processor_id)
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Refunds the payment, fully or partly, and sends Pay's refund email when
      # `Pay.send_email?(:refund, charge)`.
      #
      # Mollie finishes refunds later, so `amount_refunded` isn't added to locally: the charge is
      # synced from Mollie right after, and again by the payment's webhooks as the refund progresses.
      #
      # What is left to refund comes from Mollie's `amountRemaining`, fetched first: unlike
      # `amount_refunded` (Mollie's `amountRefunded`, refunds it has processed) it also leaves out
      # refunds that are still pending.
      #
      # @example
      #   charge.refund!                                 # everything not refunded yet
      #   charge.refund!(5_00, description: "Goodwill")  # €5.00
      #
      # @param amount_to_refund [Integer, nil] in subunits; nil refunds everything not refunded yet
      # @param options [Hash] more attributes for Mollie's create-refund call, such as
      #   `description:` or `metadata:`
      # @return [::Mollie::Payment::Refund] the refund, a `::Mollie::Refund`
      # @raise [Pay::Mollie::Error] when the amount is more than is left to refund, or Mollie refuses
      def refund!(amount_to_refund = nil, **options)
        remaining = refundable_amount
        raise Pay::Mollie::Error, "#{processor_id} has nothing left to refund" unless remaining.positive?

        amount_to_refund ||= remaining
        unless amount_to_refund.positive? && amount_to_refund <= remaining
          raise Pay::Mollie::Error,
            "#{processor_id} has #{Pay::Currency.format(remaining, currency: currency)} left to refund, not #{Pay::Currency.format(amount_to_refund, currency: currency)}"
        end

        refund = ::Mollie::Payment::Refund.create(
          options.merge(payment_id: processor_id, amount: Amount.to_mollie(amount_to_refund, currency))
        )
        sync_after_refund

        if Pay.send_email?(:refund, self)
          Pay.mailer.with(pay_customer: customer, pay_charge: self).refund.deliver_later
        end

        refund
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Mollie captures a payment when it is paid; separate capture isn't supported in v1.
      #
      # @raise [Pay::NotSupportedError] always
      def capture(**options)
        raise Pay::NotSupportedError, "Mollie captures payments when they are paid; capture isn't supported"
      end

      # Authorize-only payments aren't supported in v1.
      #
      # @raise [Pay::NotSupportedError] always
      def authorize(**options)
        raise Pay::NotSupportedError, "Mollie authorize-only payments aren't supported"
      end

      private

      # In subunits: Mollie's `amountRemaining`, or what the local record says when Mollie
      # doesn't give one
      def refundable_amount
        remaining = api_record.amount_remaining
        remaining ? Amount.to_subunits(remaining).to_i : amount - amount_refunded.to_i
      end

      # The refund exists at Mollie now, so a failed sync mustn't raise: the caller could retry and
      # refund twice. The payment's webhook syncs the charge again.
      def sync_after_refund
        sync!
      rescue Pay::Mollie::Error => e
        Rails.logger.warn "[Pay] Refunded Mollie payment #{processor_id}, but syncing its charge failed: #{e.message}"
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_charge, Pay::Mollie::Charge
