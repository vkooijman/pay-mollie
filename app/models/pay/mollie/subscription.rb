module Pay
  module Mollie
    # A Mollie subscription. `processor_id` is the Mollie subscription id (`sub_…`); it changes when
    # a canceled subscription is resumed. Implemented by [pay-mollie] 5 and 6.
    #
    # Mollie has no plans: the subscription's metadata (`pay_plan`, `pay_quantity`, `pay_name`,
    # `pay_subscription_id`) links it back to Pay. Mollie sends no webhook when a subscription
    # itself changes, so pay-mollie syncs it on each of its payments and in a reconciliation job.
    class Subscription < Pay::Subscription
      extend Pay::Sync

      # Mollie statuses that map onto a single Pay status. `active`, `canceled` and `completed`
      # depend on the local record; see {.status_attributes}.
      STATUSES = {"pending" => "incomplete", "suspended" => "past_due"}.freeze

      # Mollie subscription statuses that count as live: a new description must not be used by a
      # live subscription of the customer, and only a live Mollie subscription can replace the one
      # a Pay subscription points to (after a resume).
      LIVE_STATUSES = %w[pending active suspended].freeze

      # Mollie returns at most 250 items per page.
      PAGE_SIZE = 250

      # The Mollie subscription, when {.sync} or {Pay::Mollie::Customer#subscribe} already has it.
      attr_writer :api_record

      # Creates or updates the Pay subscription for a Mollie subscription.
      #
      # The local record is found by `processor_id`, then by the Mollie subscription's
      # `metadata.pay_subscription_id` (after a resume the Mollie subscription id changes); both
      # are scoped to the subscription's Pay customer. A new record is named `name`, then
      # `metadata.pay_name`, then `Pay.default_product_name`. Safe to run twice.
      #
      # @param subscription_id [String] the Mollie subscription id (`sub_…`)
      # @param customer_id [String, nil] the Mollie customer id (`cst_…`). Mollie only fetches a
      #   subscription through its customer; when nil, the customer of `object` or of the local
      #   subscription with this `processor_id` is used (so Pay's `sync!` works)
      # @param object [::Mollie::Subscription, nil] the subscription, when already fetched
      # @param name [String, nil] the name for a new Pay subscription
      # @return [Pay::Mollie::Subscription, nil] nil when no customer id is known, when the Mollie
      #   customer isn't a Pay customer, when the subscription wasn't created through Pay (no
      #   `pay_plan` metadata) and isn't known locally, or when it is a canceled Mollie
      #   subscription that its Pay subscription has since moved on from (after a resume)
      # @raise [Pay::Mollie::Error]
      def self.sync(subscription_id, customer_id: nil, object: nil, name: nil)
        sync_with_retries do
          customer_id ||= object&.customer_id || find_by_processor_and_id("mollie", subscription_id)&.customer&.processor_id
          return if customer_id.blank?

          object ||= ::Mollie::Customer::Subscription.get(subscription_id, customer_id: customer_id)
          return unless (pay_customer = find_pay_customer(object.customer_id.presence || customer_id))

          metadata = metadata_hash(object.metadata)
          pay_subscription = find_by(customer: pay_customer, processor_id: object.id)
          if pay_subscription.nil? && metadata["pay_subscription_id"].present?
            pay_subscription = find_by(customer: pay_customer, id: metadata["pay_subscription_id"])
          end

          if pay_subscription
            return if superseded?(pay_subscription, object)

            # with_lock reloads the record, so the status is worked out from its latest state
            pay_subscription.with_lock do
              pay_subscription.update!(attributes_for(object, pay_subscription).merge(processor_id: object.id))
            end
          elsif metadata["pay_plan"].blank?
            Rails.logger.info "[Pay] Not syncing Mollie subscription #{object.id}: it has no pay_plan metadata, so it wasn't created through Pay"
            return
          else
            pay_subscription = create!(
              attributes_for(object, nil).merge(
                customer: pay_customer,
                processor_id: object.id,
                name: name || metadata["pay_name"].presence || Pay.default_product_name,
                created_at: object.created_at
              ).compact
            )
          end

          pay_subscription.api_record = object
          pay_subscription
        end
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Finds the Pay subscription a Mollie payment belongs to: by `processor_id` =
      # `payment.subscription_id`, then by `payment.metadata.pay_subscription_id` (Mollie copies a
      # subscription's metadata onto its payments). Both are scoped to the payment's Pay customer.
      #
      # @param payment [::Mollie::Payment]
      # @return [Pay::Mollie::Subscription, nil]
      def self.find_for_payment(payment)
        return unless (pay_customer = find_pay_customer(payment.customer_id))

        if payment.subscription_id.present?
          pay_subscription = find_by(customer: pay_customer, processor_id: payment.subscription_id)
          return pay_subscription if pay_subscription
        end

        pay_subscription_id = payment.metadata.try(:pay_subscription_id)
        find_by(customer: pay_customer, id: pay_subscription_id) if pay_subscription_id.present?
      end

      # A subscription description that no live Mollie subscription of the customer uses yet.
      # Mollie requires descriptions to be unique among a customer's active subscriptions; the
      # description also appears on the payments the subscription generates.
      #
      # @example
      #   Pay::Mollie::Subscription.unique_description(pay_customer, "Basic (monthly) (default)")
      #   # => "Basic (monthly) (default)", or "Basic (monthly) (default) x7Kq2M" when that is taken
      #
      # @param pay_customer [Pay::Mollie::Customer]
      # @param base [String] the description to use when it is free
      # @param except [String, nil] a Mollie subscription id whose description doesn't count, such
      #   as the subscription being updated
      # @return [String] `base`, or `base` with a short random suffix when a live Mollie
      #   subscription of the customer already uses it
      # @raise [Pay::Mollie::Error]
      def self.unique_description(pay_customer, base, except: nil)
        return base unless pay_customer.processor_id?

        taken = mollie_subscriptions(pay_customer.processor_id)
          .select { |subscription| LIVE_STATUSES.include?(subscription.status) && subscription.id != except }
          .map(&:description)

        description = base
        description = "#{base} #{SecureRandom.alphanumeric(6)}" while taken.include?(description)
        description
      end

      # Every Mollie subscription of a Mollie customer, across all pages, newest first.
      #
      # @api private
      # @param customer_id [String] the Mollie customer id (`cst_…`)
      # @return [Array<::Mollie::Customer::Subscription>]
      # @raise [Pay::Mollie::Error]
      def self.mollie_subscriptions(customer_id)
        list = ::Mollie::Customer::Subscription.all(customer_id: customer_id, limit: PAGE_SIZE)
        subscriptions = list.to_a
        while list.links.is_a?(Hash) && list.links["next"].present?
          list = list.next
          subscriptions.concat(list.to_a)
        end
        subscriptions
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # The Pay attributes for a Mollie subscription: plan and quantity from its metadata, the
      # current period, the mandate and the status.
      #
      # @api private
      # @param object [::Mollie::Subscription]
      # @param pay_subscription [Pay::Mollie::Subscription, nil] the local record, when there is one
      # @return [Hash]
      def self.attributes_for(object, pay_subscription)
        metadata = metadata_hash(object.metadata)
        quantity = Integer(metadata["pay_quantity"].to_s, exception: false)

        attributes = {
          object: object.attributes,
          metadata: metadata,
          processor_plan: metadata["pay_plan"].presence || pay_subscription&.processor_plan,
          quantity: quantity || pay_subscription&.quantity || 1,
          trial_ends_at: nil
        }
        attributes[:payment_method_id] = object.mandate_id if object.mandate_id.present?
        attributes.merge!(period_attributes(object.next_payment_date, object.interval))
        attributes.merge!(status_attributes(object, pay_subscription))
      end

      # The current period, worked out from Mollie's `nextPaymentDate`: it ends at the start of
      # that day (in `Time.zone`) and began one interval earlier. Month ends work the way Rails
      # handles them: Mar 31 - 1 month = Feb 28 (or 29).
      #
      # A canceled or completed Mollie subscription has no next payment date; the local period
      # is kept then.
      #
      # @api private
      # @param next_payment_date [Date, nil]
      # @param interval [String] such as `"1 month"`
      # @return [Hash] `current_period_start` and `current_period_end`, or empty
      def self.period_attributes(next_payment_date, interval)
        return {} if next_payment_date.nil? || !Pay::Mollie::Interval.valid?(interval)

        {
          current_period_start: (next_payment_date - Pay::Mollie::Interval.parse(interval)).in_time_zone,
          current_period_end: next_payment_date.in_time_zone
        }
      end

      # Maps Mollie's subscription status onto Pay's `status` (and `ends_at`).
      #
      # - `pending` (waiting for a mandate) → `incomplete`; `suspended` (mandate became invalid)
      #   → `past_due`.
      # - `active` → `active`, except that a local `past_due` is kept while
      #   `data["mollie_failed_payment_id"]` is set. [pay-mollie] 9 sets both when a renewal
      #   payment fails, and clears the key and sets `active` when a later payment of the
      #   subscription is paid. Mollie keeps the subscription `active` while it retries, so sync
      #   must not wipe `past_due` (and needs no API call to decide).
      #   A local `ends_at` is kept as well: a Mollie cancel is immediate and final, so on an
      #   active Mollie subscription it can only come from a `cancel` ([pay-mollie] 6) that hasn't
      #   reached Mollie yet. It is cleared when the record moves to a new Mollie subscription
      #   (after a resume).
      # - `canceled` / `completed`:
      #   - `ends_at` set locally by `cancel` and still in the future → keep it and the status
      #     (`active`, or `past_due` as above) until then: the grace period up to the paid-through
      #     date, stored the way Pay's Stripe and Lemon Squeezy processors store it, so `active?`,
      #     `subscribed?` and `on_grace_period?` are true until then;
      #   - `ends_at` set and passed → `canceled`;
      #   - no `ends_at` (Mollie canceled it, for example after failed retries, or it completed)
      #     → `canceled`, with `ends_at` = Mollie's `canceledAt`, or now.
      #
      # @api private
      # @param object [::Mollie::Subscription]
      # @param pay_subscription [Pay::Mollie::Subscription, nil]
      # @return [Hash] `status`, and `ends_at` when it changes
      def self.status_attributes(object, pay_subscription)
        case object.status
        when "active"
          attributes = {status: active_status(pay_subscription)}
          attributes[:ends_at] = nil if pay_subscription && pay_subscription.processor_id != object.id
          attributes
        when "canceled", "completed"
          ends_at = pay_subscription&.ends_at
          if ends_at.nil?
            {status: "canceled", ends_at: object.canceled_at || Time.current}
          elsif ends_at.future?
            {status: active_status(pay_subscription)}
          else
            {status: "canceled"}
          end
        else
          {status: STATUSES.fetch(object.status, object.status)}
        end
      end

      # `active`, or `past_due` while [pay-mollie] 9 has recorded a failed renewal payment.
      #
      # @api private
      def self.active_status(pay_subscription)
        return "active" unless pay_subscription&.past_due?

        pay_subscription.data.to_h.stringify_keys["mollie_failed_payment_id"].present? ? "past_due" : "active"
      end

      # Whether `object` is a canceled Mollie subscription that `pay_subscription` has moved on
      # from: after a resume the Pay subscription points to a new Mollie subscription with the
      # same `pay_subscription_id` metadata, and syncing the old one must not overwrite it.
      #
      # @api private
      def self.superseded?(pay_subscription, object)
        pay_subscription.processor_id != object.id && !LIVE_STATUSES.include?(object.status)
      end

      # Mollie metadata (an OpenStruct, a Hash, a String or nil) as a Hash with String keys.
      #
      # @api private
      def self.metadata_hash(metadata)
        (metadata.is_a?(Hash) || metadata.is_a?(OpenStruct)) ? metadata.to_h.deep_stringify_keys : {}
      end

      private_class_method :period_attributes, :status_attributes, :active_status, :superseded?, :metadata_hash

      # The Mollie subscription, fetched through its customer and memoised.
      #
      # @return [::Mollie::Customer::Subscription]
      # @raise [Pay::Mollie::Error]
      def api_record
        @api_record ||= ::Mollie::Customer::Subscription.get(processor_id, customer_id: customer.processor_id)
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Fetches this subscription from Mollie, syncs it and reloads it.
      #
      # @param options [Hash] passed to {.sync}; `customer_id` defaults to the customer's
      # @return [Pay::Mollie::Subscription] self, reloaded
      # @raise [Pay::Mollie::Error]
      def sync!(**options)
        @api_record = nil
        super(**options.with_defaults(customer_id: customer.processor_id))
      end

      # Mollie subscriptions can't be paused.
      #
      # @return [false]
      def paused?
        false
      end

      # @raise [Pay::NotSupportedError] always: Mollie can't pause subscriptions
      def pause(**options)
        raise Pay::NotSupportedError, "Mollie does not support pausing subscriptions"
      end

      # @raise [Pay::NotSupportedError] always: Mollie can't pause subscriptions
      def unpause(**options)
        raise Pay::NotSupportedError, "Mollie does not support pausing subscriptions"
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_subscription, Pay::Mollie::Subscription
