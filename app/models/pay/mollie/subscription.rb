module Pay
  module Mollie
    # A Mollie subscription. `processor_id` is the Mollie subscription id (`sub_…`); it changes when
    # a canceled subscription is resumed.
    #
    # Mollie has no plans: the subscription's metadata (`pay_plan`, `pay_quantity`, `pay_name`,
    # `pay_subscription_id`) links it back to Pay. Mollie sends no webhook when a subscription
    # itself changes, so pay-mollie syncs it on each of its payments and in a reconciliation job.
    class Subscription < Pay::Subscription
      extend Pay::Sync

      # Mollie statuses that map onto a single Pay status. `active`, `canceled` and `completed`
      # depend on the local record; see {.status_attributes}.
      # @api private
      STATUSES = {"pending" => "incomplete", "suspended" => "past_due"}.freeze

      # Mollie subscription statuses that count as live: a new description must not be used by a
      # live subscription of the customer, and only a live Mollie subscription can replace the one
      # a Pay subscription points to (after a resume).
      # @api private
      LIVE_STATUSES = %w[pending active suspended].freeze

      # Mollie returns at most 250 items per page.
      # @api private
      PAGE_SIZE = 250

      # The Mollie subscription, when {.sync} or {Pay::Mollie::Customer#subscribe} already has it.
      # @api private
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
      # @api private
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
      # @api private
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
        period = period_attributes(object.next_payment_date, object.interval)
        # The period didn't move (for example a swap to another interval): it still began when it
        # began, not one new interval before its end
        if period.any? && pay_subscription&.current_period_start && pay_subscription.current_period_end == period[:current_period_end]
          period = period.except(:current_period_start)
        end
        attributes.merge!(period)
        attributes.merge!(status_attributes(object, pay_subscription))
      end

      # The current period, worked out from Mollie's `nextPaymentDate`: it ends at the start of
      # that day (in `Time.zone`) and began one interval earlier. Month ends work the way Rails
      # handles them: Mar 31 - 1 month = Feb 28 (or 29).
      #
      # A canceled or completed Mollie subscription has no next payment date; the local period
      # is kept then.
      #
      # {attributes_for} keeps the local start while the end doesn't change, so changing the
      # interval mid-period doesn't move the start of the period the customer already paid for.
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
      #   `data["mollie_failed_payment_id"]` is set. {Pay::Mollie::Renewals} sets both when a renewal
      #   payment fails, and clears the key and sets `active` when a later payment of the
      #   subscription is paid. Mollie keeps the subscription `active` while it retries, so sync
      #   must not wipe `past_due` (and needs no API call to decide).
      #   A local `ends_at` is kept as well: a Mollie cancel is immediate and final, so on an
      #   active Mollie subscription it can only come from a {#cancel} that hasn't
      #   reached Mollie yet. It is cleared when the record moves to a new Mollie subscription
      #   (after a resume).
      # - `canceled` / `completed`:
      #   - `ends_at` set locally by `cancel` and still in the future → keep it and the status
      #     (`active`, or `past_due` as above) until then: the grace period up to the paid-through
      #     date, stored the way Pay's Stripe and Lemon Squeezy processors store it, so `active?`,
      #     `subscribed?` and `on_grace_period?` are true until then;
      #   - `ends_at` set and passed → `canceled`;
      #   - no `ends_at`, the local status `active` and its period not over yet (canceled outside
      #     the app, for example in the Mollie dashboard or through the API) → the same grace
      #     period as a `cancel`: `ends_at` = the end of the paid-through day (the day of
      #     `current_period_end`), status kept until then. Mollie stops future payments, but the
      #     period is paid;
      #   - otherwise no `ends_at` (Mollie canceled it after failed retries, so the period wasn't
      #     paid, or there is no known period) → `canceled`, with `ends_at` = Mollie's
      #     `canceledAt`, or now.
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
            paid_through = paid_period_end(pay_subscription)
            if paid_through&.future?
              {status: "active", ends_at: paid_through}
            else
              {status: "canceled", ends_at: object.canceled_at || Time.current}
            end
          elsif ends_at.future?
            {status: active_status(pay_subscription)}
          else
            {status: "canceled"}
          end
        else
          {status: STATUSES.fetch(object.status, object.status)}
        end
      end

      # The end of the paid-through day of an active subscription (as {#cancel} sets `ends_at`),
      # from its local `current_period_end`; nil for other statuses or without a period.
      #
      # @api private
      def self.paid_period_end(pay_subscription)
        return unless pay_subscription&.status == "active" && pay_subscription.current_period_end

        pay_subscription.current_period_end.in_time_zone.to_date.in_time_zone.end_of_day.change(usec: 0)
      end

      # `active`, or `past_due` while a failed renewal payment is recorded.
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

      private_class_method :period_attributes, :status_attributes, :paid_period_end, :active_status, :superseded?, :metadata_hash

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

      # == Lifecycle
      #
      # Mollie can create, update and cancel a subscription, nothing else: a cancel is immediate
      # and final. Pay's lifecycle is emulated on top of that:
      #
      # - `cancel` cancels at Mollie straight away (no future payments) and keeps access locally
      #   until the paid-through date (`ends_at`), Pay's grace period.
      # - `resume` creates a new Mollie subscription that starts on `ends_at`, and moves this Pay
      #   subscription to it.
      # - `swap` and `change_quantity` PATCH the Mollie subscription; the new amount applies from
      #   the next payment (no proration).

      # Message for changes Mollie refuses on a canceled subscription.
      # @api private
      ENDED_MESSAGE = "This subscription has ended and Mollie can't change a canceled subscription; start a new one instead"

      # Whether {#resume} can bring the subscription back: only during the grace period of a
      # {#cancel}.
      #
      # @return [Boolean]
      def resumable?
        on_grace_period?
      end

      # Cancels at the end of the paid period.
      #
      # Mollie can only cancel immediately (it stops all future payments at once), so the Mollie
      # subscription is canceled now while the Pay subscription keeps access until the paid-through
      # date: `ends_at` is set to the end of that day (in `Time.zone`) and `status` stays as it is,
      # so `active?` and `on_grace_period?` are true until then. The paid-through date is Mollie's
      # next payment date, read before canceling (Mollie's cancel response leaves it out), or else
      # the local `current_period_end`.
      #
      # `ends_at` is saved before the Mollie call, so a sync running in between keeps it; it is
      # rolled back when Mollie's cancel fails.
      #
      # A `past_due` subscription is canceled immediately ({#cancel_now!}), as Pay does for Stripe,
      # unless `past_due_cancel_now: false` is passed. An `incomplete` subscription, or one without
      # a paid-through date in the future, has no paid period and is canceled immediately too.
      #
      # @example
      #   subscription.cancel
      #   subscription.cancel(past_due_cancel_now: false)
      #
      # @param options [Hash] `past_due_cancel_now:`; other options (such as `prorate:`) are
      #   accepted and ignored
      # @return [void]
      # @raise [Pay::Mollie::Error] when Mollie refuses the cancel (the local record is unchanged)
      def cancel(**options)
        return if canceled?
        return cancel_now!(**options) if past_due? && options.fetch(:past_due_cancel_now, true)
        return cancel_now!(**options) if incomplete?

        paid_through = paid_through_time
        return cancel_now!(**options) if paid_through.nil? || !paid_through.future?

        update!(ends_at: paid_through)
        begin
          cancel_at_mollie
        rescue
          update!(ends_at: nil)
          raise
        end
      end

      # Cancels immediately, at Mollie (unless Mollie has canceled it already) and locally:
      # `status` becomes `canceled` and `ends_at` now. Pay's `before_destroy` calls this for an
      # active subscription.
      #
      # There is no refund or proration in v1: the current period isn't credited.
      #
      # @example Jumpstart Pro
      #   subscription.cancel_now!(invoice_now: true)
      #
      # @param options [Hash] accepted and ignored (such as `invoice_now:` or `prorate:`)
      # @return [void]
      # @raise [Pay::Mollie::Error] when Mollie refuses the cancel
      def cancel_now!(**options)
        return if ended?

        cancel_at_mollie
        update!(status: "canceled", ends_at: Time.current)
      end

      # Resumes a subscription during the grace period of a {#cancel}.
      #
      # Mollie can't undo a cancel, so a **new** Mollie subscription is created for the plan and
      # quantity, starting on the old paid-through date (`ends_at`), so there is no double charge
      # and no gap. It gets the customer's default mandate (otherwise the old subscription's), a
      # unique description, the webhook URL and the metadata, including `pay_subscription_id`.
      # This Pay subscription moves to it: `processor_id` becomes the new `sub_…`, the old id is
      # appended to `data["mollie_previous_subscription_ids"]` and `ends_at` is cleared. Payments of
      # the new Mollie subscription link to this Pay subscription.
      #
      # When the cancel never reached Mollie (its subscription is still live), only `ends_at` is
      # cleared.
      #
      # @param options [Hash] accepted and ignored
      # @return [Pay::Mollie::Subscription] self
      # @raise [Pay::Mollie::Error] when the subscription isn't on its grace period, or Mollie
      #   refuses the new subscription
      def resume(**options)
        raise Pay::Mollie::Error, "You can only resume subscriptions within their grace period" unless on_grace_period?

        old = fetch_api_record_or_nil
        if old && LIVE_STATUSES.include?(old.status)
          update!(ends_at: nil)
          return self
        end

        mollie_plan = Pay::Mollie.plan_for(processor_plan, quantity: quantity)
        created = ::Mollie::Customer::Subscription.create(
          customer_id: customer.processor_id,
          amount: mollie_plan.mollie_amount,
          interval: mollie_plan.interval,
          description: self.class.unique_description(customer, mollie_description(mollie_plan)),
          mandate_id: resume_mandate_id(old),
          start_date: ends_at.in_time_zone.to_date.iso8601,
          webhook_url: Pay::Mollie.webhook_url,
          metadata: mollie_metadata(mollie_plan, metadata)
        )

        previous_id = processor_id
        with_lock do
          history = Array(data.to_h["mollie_previous_subscription_ids"])
          update!(data: data.to_h.merge("mollie_previous_subscription_ids" => history | [previous_id]))
        end
        self.class.sync(created.id, customer_id: customer.processor_id, object: created)
        reload
        @api_record = created
        self
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Changes the plan. The Mollie subscription is PATCHed with the plan's amount × quantity,
      # interval and a unique description, and its metadata (Mollie replaces it, so every key is
      # sent, `pay_plan` changed). There is **no proration**: the new amount applies from the next
      # payment.
      #
      # When the interval changes and Mollie moves the next payment date, the date is PATCHed back
      # to what it was, so the paid period is neither cut short nor charged twice.
      #
      # A subscription on its grace period is resumed first, so a plan change brings it back
      # (as with Stripe).
      #
      # @example
      #   subscription.swap("basic_yearly")
      #
      # @param plan [String] the new plan id, resolved with {Pay::Mollie.plan_for}
      # @param options [Hash] accepted and ignored (such as `prorate:` or `proration_behavior:`)
      # @return [Pay::Mollie::Subscription] self, synced
      # @raise [Pay::Mollie::Error] when the subscription has ended, the plan is invalid or Mollie
      #   refuses the update
      def swap(plan, **options)
        plan = plan.to_s if plan.is_a?(Symbol)
        raise ArgumentError, "plan must be a string" unless plan.is_a?(String)
        raise Pay::Mollie::Error, ENDED_MESSAGE if ended?

        mollie_plan = Pay::Mollie.plan_for(plan, quantity: quantity)
        resume if on_grace_period?

        @api_record = nil
        current = api_record
        raise Pay::Mollie::Error, ENDED_MESSAGE unless LIVE_STATUSES.include?(current.status)

        updated = ::Mollie::Customer::Subscription.update(processor_id,
          customer_id: customer.processor_id,
          amount: mollie_plan.mollie_amount,
          interval: mollie_plan.interval,
          description: self.class.unique_description(customer, mollie_description(mollie_plan), except: processor_id),
          metadata: mollie_metadata(mollie_plan, current.metadata))

        if current.next_payment_date && updated.next_payment_date != current.next_payment_date
          # Keep the next payment on the date the customer has paid up to.
          updated = ::Mollie::Customer::Subscription.update(processor_id,
            customer_id: customer.processor_id, start_date: current.next_payment_date.iso8601)
        end

        apply_mollie_update(updated)
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Changes the quantity (seats). The Mollie subscription is PATCHed with the plan's amount ×
      # `quantity` and `metadata.pay_quantity`; the new amount applies from the next payment (no
      # proration).
      #
      # On the grace period the Mollie subscription is already canceled, so only the local
      # quantity changes; {#resume} creates the new Mollie subscription with it.
      #
      # @param quantity [Integer] at least 1
      # @param options [Hash] accepted and ignored (such as `prorate:`)
      # @return [Pay::Mollie::Subscription] self
      # @raise [ArgumentError] when quantity isn't an Integer of at least 1
      # @raise [Pay::Mollie::Error] when the subscription has ended or Mollie refuses the update
      def change_quantity(quantity, **options)
        quantity = Integer(quantity, exception: false) unless quantity.is_a?(Integer)
        raise ArgumentError, "quantity must be an Integer of at least 1" unless quantity.is_a?(Integer) && quantity >= 1
        raise Pay::Mollie::Error, ENDED_MESSAGE if ended?

        mollie_plan = Pay::Mollie.plan_for(processor_plan, quantity: quantity)
        if on_grace_period?
          update!(quantity: quantity, metadata: metadata.to_h.merge("pay_quantity" => quantity))
          return self
        end

        updated = ::Mollie::Customer::Subscription.update(processor_id,
          customer_id: customer.processor_id,
          amount: mollie_plan.mollie_amount,
          metadata: mollie_metadata(mollie_plan, metadata))
        apply_mollie_update(updated)
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Mollie retries a failed renewal itself (up to 5 times, daily) and cancels the subscription
      # when they all fail; see {Pay::Mollie::Renewals}. There is no API to retry it sooner.
      #
      # @raise [Pay::NotSupportedError] always
      def retry_failed_payment(**options)
        raise Pay::NotSupportedError, "Mollie retries failed subscription payments itself and has no API to retry them sooner; ask the customer to update their card with checkout(mode: :setup)"
      end

      # Mollie has no invoices to pay: a subscription's payments are created and retried by Mollie.
      #
      # @raise [Pay::NotSupportedError] always
      def pay_open_invoices(**options)
        raise Pay::NotSupportedError, "Mollie has no open invoices: it creates and retries subscription payments itself"
      end

      # The end of the paid-through day: Mollie's next payment date (fetched fresh), otherwise the
      # local current_period_end. nil when neither is known.
      private def paid_through_time
        date = fetch_api_record_or_nil&.next_payment_date || current_period_end&.in_time_zone&.to_date
        date&.in_time_zone&.end_of_day&.change(usec: 0)
      end

      # The Mollie subscription fetched again, or nil when Mollie doesn't know it.
      private def fetch_api_record_or_nil
        @api_record = nil
        api_record
      rescue Pay::Mollie::Error => e
        raise unless e.not_found?
        nil
      end

      # Cancels the Mollie subscription. A subscription Mollie no longer has, or has canceled or
      # completed already, counts as canceled (Mollie answers a second cancel with an error).
      #
      # @return [::Mollie::Customer::Subscription, nil] the canceled subscription, when Mollie
      #   returned it
      private def cancel_at_mollie
        response = ::Mollie::Customer::Subscription.delete(processor_id, customer_id: customer.processor_id)
        @api_record = ::Mollie::Customer::Subscription.new(response) if response.is_a?(Hash) && response["id"].present?
      rescue ::Mollie::ResourceNotFoundError
        Rails.logger.info "[Pay] Mollie subscription #{processor_id} no longer exists; treating it as canceled"
        nil
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e unless e.is_a?(::Mollie::RequestError) && e.status.to_i.between?(400, 499)

        current = fetch_api_record_or_nil
        raise Pay::Mollie::Error, e if current && LIVE_STATUSES.include?(current.status)
        current
      end

      # The mandate for a resumed subscription: the default payment method's, otherwise the old
      # Mollie subscription's (a canceled subscription isn't moved by `make_default!`).
      private def resume_mandate_id(old)
        customer.default_payment_method&.processor_id.presence || old&.mandate_id.presence || payment_method_id.presence
      end

      # `"<plan description> (<name>)"`, as {Pay::Mollie::Customer#subscribe} describes it.
      private def mollie_description(mollie_plan)
        "#{mollie_plan.description} (#{name})"
      end

      # The full metadata for the Mollie subscription: `base` (Mollie replaces metadata on update,
      # so keys the app added are kept) with pay-mollie's keys.
      private def mollie_metadata(mollie_plan, base)
        base = (base.is_a?(Hash) || base.is_a?(OpenStruct)) ? base.to_h.deep_stringify_keys : {}
        base.merge(
          "pay_subscription_id" => id,
          "pay_name" => name,
          "pay_plan" => mollie_plan.processor_plan,
          "pay_quantity" => mollie_plan.quantity
        )
      end

      # Syncs this record from an updated Mollie subscription and returns self, reloaded.
      private def apply_mollie_update(updated)
        self.class.sync(updated.id, customer_id: customer.processor_id, object: updated)
        reload
        @api_record = updated
        self
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_subscription, Pay::Mollie::Subscription
