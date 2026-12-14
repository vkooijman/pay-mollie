module Pay
  module Mollie
    # Failed renewals and their recovery.
    #
    # Mollie keeps a subscription `active` while it retries a failed renewal (up to 5 times, about
    # once a day, each retry a new payment), then cancels it without a webhook for the subscription
    # itself. pay-mollie records the failure on the Pay subscription and lets the subscription sync
    # ({Pay::Mollie::Subscription.sync}) do the rest:
    #
    # - a failed renewal sets `status: "past_due"` and `data["mollie_failed_payment_id"]`; the sync
    #   keeps `past_due` while that key is set and Mollie says `active`, and turns the subscription
    #   `canceled` once Mollie has canceled it;
    # - a later paid payment of the subscription clears the key and sets `active` again.
    #
    # Webhooks can arrive late, twice, and out of order (Mollie retries a webhook for about 26
    # hours, and a retry of the payment can be created meanwhile). So payments are ordered by
    # Mollie's `createdAt`, never by the order their webhooks arrive in:
    #
    # - a paid payment clears the recorded failure unless it was created before the failed payment
    #   (a late or repeated webhook of an earlier renewal);
    # - a failed payment is ignored when a paid payment of the subscription created after it has
    #   been seen (`data["mollie_last_paid_payment_at"]`), or when a failed payment created after it
    #   is already recorded;
    # - both ignore payments of a Mollie subscription the Pay subscription has moved on from (after
    #   a resume, `processor_id` is a new Mollie subscription).
    #
    # Keys in the Pay subscription's `data`:
    #
    # - `mollie_failed_payment_id`, `mollie_failed_payment_at` (its `createdAt`, ISO 8601) and
    #   `mollie_failure_reason` (Mollie's `details.failureReason`, when given): the unresolved
    #   failed renewal;
    # - `mollie_last_paid_payment_at`: `createdAt` of the newest paid renewal seen;
    # - `mollie_payment_failed_emails`: the failed payment ids the payment-failed email was sent
    #   for (the last {NOTIFIED_LIMIT}).
    # @api private
    module Renewals
      # How many notified failed payment ids are kept. Mollie retries a renewal at most 5 times.
      NOTIFIED_LIMIT = 10

      # The `data` keys that describe an unresolved failed renewal
      FAILURE_KEYS = %w[mollie_failed_payment_id mollie_failed_payment_at mollie_failure_reason].freeze

      class << self
        # @see Pay::Mollie.handle_failed_payment
        def handle_failed_payment(payment)
          return unless payment.failed? && recurring?(payment)
          return unless (pay_subscription = Pay::Mollie::Subscription.find_for_payment(payment))
          return if moved_on?(pay_subscription, payment)

          email = Pay.send_email?(:payment_failed, pay_subscription)
          failure_reason = payment.details.try(:failure_reason).presence
          stale = recorded = notify = false

          pay_subscription.with_lock do
            data = data_of(pay_subscription)
            if stale_failure?(data, payment)
              stale = true
              next
            end

            recorded = data["mollie_failed_payment_id"] != payment.id
            notified = Array(data["mollie_payment_failed_emails"])
            notify = email && !notified.include?(payment.id)

            data.except!(*FAILURE_KEYS)
            data.merge!({
              "mollie_failed_payment_id" => payment.id,
              "mollie_failed_payment_at" => payment.created_at&.utc&.iso8601,
              "mollie_failure_reason" => failure_reason
            }.compact)
            data["mollie_payment_failed_emails"] = (notified + [payment.id]).last(NOTIFIED_LIMIT) if notify

            pay_subscription.update!(status: "past_due", data: data)
          end
          return pay_subscription if stale

          if notify
            Pay.mailer.with(
              pay_customer: pay_subscription.customer,
              pay_subscription: pay_subscription,
              mollie_payment_id: payment.id,
              mollie_failure_reason: failure_reason
            ).payment_failed.deliver_later
          end

          resync(pay_subscription)
          Pay::Webhooks.instrument(type: "mollie.subscription.past_due", event: pay_subscription) if recorded
          pay_subscription
        end

        # @see Pay::Mollie.handle_paid_payment
        def handle_paid_payment(payment)
          return unless payment.paid? && recurring?(payment)
          return unless (pay_subscription = Pay::Mollie::Subscription.find_for_payment(payment))
          return if moved_on?(pay_subscription, payment)

          created_at = payment.created_at
          pay_subscription.with_lock do
            data = data_of(pay_subscription)
            changed = false

            last_paid_at = parse_time(data["mollie_last_paid_payment_at"])
            if created_at && (last_paid_at.nil? || created_at > last_paid_at)
              data["mollie_last_paid_payment_at"] = created_at.utc.iso8601
              changed = true
            end

            attributes = {}
            if clears_failure?(data, payment)
              data.except!(*FAILURE_KEYS)
              changed = true
              attributes[:status] = "active" if pay_subscription.past_due?
            end

            pay_subscription.update!(attributes.merge(data: data)) if changed
          end
          pay_subscription
        end

        private

        def recurring?(payment)
          payment.sequence_type == ::Mollie::Payment::RECURRINGTYPE_RECURRING
        end

        # A payment of a Mollie subscription the Pay subscription no longer points to (resumed
        # since). Payments linked only through metadata count as the current subscription's.
        def moved_on?(pay_subscription, payment)
          payment.subscription_id.present? && payment.subscription_id != pay_subscription.processor_id
        end

        def stale_failure?(data, payment)
          created_at = payment.created_at
          return false if created_at.nil?

          last_paid_at = parse_time(data["mollie_last_paid_payment_at"])
          return true if last_paid_at && last_paid_at > created_at

          recorded_at = parse_time(data["mollie_failed_payment_at"])
          data["mollie_failed_payment_id"].present? && data["mollie_failed_payment_id"] != payment.id &&
            recorded_at.present? && created_at < recorded_at
        end

        def clears_failure?(data, payment)
          failed_id = data["mollie_failed_payment_id"]
          return false if failed_id.blank? || failed_id == payment.id

          failed_at = parse_time(data["mollie_failed_payment_at"])
          failed_at.nil? || payment.created_at.nil? || payment.created_at >= failed_at
        end

        # Brings the subscription up to date after a failure: when Mollie has already canceled it,
        # the sync's mapping turns `past_due` into `canceled` with `ends_at`. The failure is already
        # saved and the dispatcher synced the subscription just before, so an error here is logged
        # rather than raised; the next payment webhook or the reconciliation job syncs it again.
        def resync(pay_subscription)
          pay_subscription.sync!
        rescue Pay::Mollie::Error => e
          Rails.logger.warn "[Pay] Couldn't sync Mollie subscription #{pay_subscription.processor_id} after a failed payment: #{e.message}"
          pay_subscription.reload
        end

        def data_of(pay_subscription)
          pay_subscription.data.to_h.stringify_keys
        end

        def parse_time(value)
          Time.iso8601(value.to_s) if value.present?
        rescue ArgumentError
          nil
        end
      end
    end

    # Records a failed renewal: called by the webhook dispatcher for a `failed` payment with
    # `sequenceType` `recurring` that belongs to a subscription. Safe to run twice.
    #
    # Unless the payment is stale (see {Renewals}), it sets the Pay subscription's `status` to
    # `past_due` and stores `data["mollie_failed_payment_id"]`, `data["mollie_failed_payment_at"]`
    # and `data["mollie_failure_reason"]`. Then it:
    #
    # - sends Pay's `payment_failed` email when `Pay.send_email?(:payment_failed, pay_subscription)`,
    #   once per failed payment id (claimed under a row lock, kept in
    #   `data["mollie_payment_failed_emails"]`). The mailer gets `pay_customer`, `pay_subscription`,
    #   `mollie_payment_id` and `mollie_failure_reason` as params;
    # - syncs the subscription from Mollie, so a subscription Mollie already canceled ends up
    #   `canceled` with `ends_at`;
    # - fires `mollie.subscription.past_due` with the (synced) Pay subscription, once per failed
    #   payment id. The subscription may already be `canceled` by then.
    #
    # @param payment [::Mollie::Payment] the failed payment
    # @return [Pay::Mollie::Subscription, nil] the subscription, or nil when the payment isn't a
    #   failed renewal of a known Pay subscription or belongs to a Mollie subscription it moved on from
    # @api private
    def self.handle_failed_payment(payment)
      Renewals.handle_failed_payment(payment)
    end

    # Records a paid renewal: called by the webhook dispatcher, after the subscription sync, for a
    # `paid` payment with `sequenceType` `recurring` that belongs to a subscription. Safe to run twice.
    #
    # Clears a recorded failed renewal (and sets a `past_due` subscription back to `active`) when
    # the paid payment is not older than the failed one: a successful Mollie retry, or the next
    # renewal on a new card. Also remembers the newest paid renewal
    # (`data["mollie_last_paid_payment_at"]`), so a late webhook of an older failed payment can't
    # mark the subscription `past_due` again.
    #
    # @param payment [::Mollie::Payment] the paid payment
    # @return [Pay::Mollie::Subscription, nil] the subscription, or nil when the payment isn't a
    #   paid renewal of a known Pay subscription or belongs to a Mollie subscription it moved on from
    # @api private
    def self.handle_paid_payment(payment)
      Renewals.handle_paid_payment(payment)
    end
  end
end
