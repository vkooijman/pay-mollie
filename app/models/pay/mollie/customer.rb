module Pay
  module Mollie
    # A Pay customer whose payments run through Mollie. `processor_id` is the Mollie customer id (`cst_…`).
    class Customer < Pay::Customer
      include Pay::Routing

      has_many :charges, dependent: :destroy, class_name: "Pay::Mollie::Charge"
      has_many :subscriptions, dependent: :destroy, class_name: "Pay::Mollie::Subscription"
      has_many :payment_methods, dependent: :destroy, class_name: "Pay::Mollie::PaymentMethod"
      has_one :default_payment_method, -> { where(default: true) }, class_name: "Pay::Mollie::PaymentMethod"

      # The attributes pay-mollie keeps in sync on the Mollie customer.
      #
      # @return [Hash] `name` and `email`
      def api_record_attributes
        {name: customer_name.presence, email: email}
      end

      # Fetches the Mollie customer, creating it first when this customer has none yet.
      #
      # A new Mollie customer gets {api_record_attributes} and `metadata.pay_customer_id`. Creating
      # happens under a row lock, so two concurrent calls create one Mollie customer; fetching an
      # existing one takes no lock.
      #
      # @return [::Mollie::Customer]
      # @raise [Pay::Mollie::Error]
      def api_record
        if processor_id?
          ::Mollie::Customer.get(processor_id)
        else
          created = with_lock do
            unless processor_id?
              ::Mollie::Customer.create(api_record_attributes.merge(metadata: {pay_customer_id: id})).tap do |mollie_customer|
                update!(processor_id: mollie_customer.id)
              end
            end
          end
          created || api_record
        end
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Updates the Mollie customer with {api_record_attributes} merged with `attributes`.
      # Pay's CustomerSyncJob calls this when the owner's email changes.
      #
      # @param attributes [Hash] extra Mollie customer attributes, such as `locale:`
      # @return [::Mollie::Customer]
      # @raise [Pay::Mollie::Error]
      def update_api_record(**attributes)
        api_record unless processor_id?
        ::Mollie::Customer.update(processor_id, api_record_attributes.merge(attributes))
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Mollie creates payment methods (mandates) only through a paid first payment.
      #
      # @raise [Pay::NotSupportedError] always; use `checkout(mode: :setup)`
      def add_payment_method(payment_method_id = nil, default: true)
        raise Pay::NotSupportedError, "Mollie adds payment methods through a hosted checkout: use checkout(mode: :setup)"
      end

      # @raise [Pay::NotSupportedError] always; use `checkout(mode: :setup)`
      def update_payment_method(payment_method_id = nil)
        raise Pay::NotSupportedError, "Mollie adds payment methods through a hosted checkout: use checkout(mode: :setup)"
      end

      # == Payment methods ([pay-mollie] 4: sync_payment_methods)
      #

      # @!attribute mollie_default_mandate_id
      #   The mandate the customer chose as default with {Pay::Mollie::PaymentMethod#make_default!}.
      #   Syncs keep it the default while it exists; without it the newest valid mandate is default.
      #   @return [String, nil]
      store_accessor :data, :mollie_default_mandate_id

      # Mirrors the customer's Mollie mandates as payment methods: valid and pending mandates are
      # created or updated, and payment methods whose mandate is gone or invalid are removed.
      # Safe to run twice.
      #
      # @return [Array<Pay::Mollie::PaymentMethod>] the customer's payment methods after the sync
      # @raise [Pay::Mollie::Error]
      def sync_payment_methods
        return [] unless processor_id?

        mandates = Pay::Mollie::PaymentMethod.all_pages(::Mollie::Customer::Mandate.all(customer_id: processor_id, limit: 250))
        mandates.each do |mandate|
          Pay::Mollie::PaymentMethod.sync(mandate.id, customer_id: processor_id, object: mandate, customer: self)
        end

        kept = mandates.reject(&:invalid?).map(&:id)
        gone = payment_methods.where.not(processor_id: kept).pluck(:processor_id)
        Pay::Mollie::PaymentMethod.remove(self, gone) if gone.any?

        payment_methods.reload.to_a
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # (end of payment methods)

      # == Subscriptions ([pay-mollie] 5: subscribe, sync_subscriptions)
      #

      # Starts a Mollie subscription for a customer that already has a valid mandate, and syncs it
      # into a Pay subscription. New customers have no mandate yet: start their subscription with
      # `checkout(mode: :subscription)` instead.
      #
      # The mandate is the default payment method's, otherwise the customer's first valid mandate
      # at Mollie. Mollie charges the first payment on the start date. The Mollie subscription
      # gets a description that is unique among the customer's live subscriptions
      # (`"<plan description> (<name>)"`), pay-mollie's webhook URL, and the metadata
      # `pay_name`, `pay_plan`, `pay_quantity` and, once the Pay subscription exists,
      # `pay_subscription_id`.
      #
      # @example
      #   user.payment_processor.subscribe(plan: "basic_monthly", quantity: 3)
      #   user.payment_processor.subscribe(plan: "basic_monthly", start_date: Date.current + 1.month)
      #
      # @param name [String] the Pay subscription name
      # @param plan [String] the plan id, resolved with {Pay::Mollie.plan_for}
      # @param quantity [Integer] number of units (seats); the amount is the plan's amount × quantity
      # @param options [Hash]
      # @option options [Date, String] :start_date the date of the first charge (default today)
      # @option options [String] :mandate_id the mandate to charge (default: as described above)
      # @option options [Hash] :metadata extra metadata for the Mollie subscription; pay-mollie's own
      #   keys (`pay_name`, `pay_plan`, `pay_quantity`, `pay_subscription_id`) take precedence
      # @return [Pay::Mollie::Subscription]
      # @raise [Pay::Mollie::Error] when the customer has no valid mandate, the plan is invalid or
      #   Mollie rejects the subscription
      def subscribe(name: Pay.default_product_name, plan: Pay.default_plan_name, quantity: 1, **options)
        mollie_plan = Pay::Mollie.plan_for(plan, quantity: quantity)
        mandate_id = options[:mandate_id].presence || subscription_mandate_id
        raise Pay::Mollie::Error, "Customer has no valid mandate; start the subscription with checkout(mode: :subscription)" if mandate_id.blank?

        metadata = options[:metadata].to_h.symbolize_keys.merge(pay_name: name, pay_plan: mollie_plan.processor_plan, pay_quantity: mollie_plan.quantity)
        start_date = options[:start_date] || Date.current
        attributes = {
          customer_id: processor_id,
          amount: mollie_plan.mollie_amount,
          interval: mollie_plan.interval,
          description: Pay::Mollie::Subscription.unique_description(self, "#{mollie_plan.description} (#{name})"),
          mandate_id: mandate_id,
          start_date: start_date.respond_to?(:to_date) ? start_date.to_date.iso8601 : start_date.to_s,
          webhook_url: Pay::Mollie.webhook_url,
          metadata: metadata
        }

        mollie_subscription = ::Mollie::Customer::Subscription.create(attributes)
        pay_subscription = Pay::Mollie::Subscription.sync(mollie_subscription.id, customer_id: processor_id, object: mollie_subscription, name: name)
        link_mollie_subscription(pay_subscription, metadata) || pay_subscription
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Syncs every Mollie subscription of this customer (all pages) into Pay subscriptions.
      #
      # @return [Array<Pay::Mollie::Subscription>] the synced subscriptions; Mollie subscriptions
      #   that {Pay::Mollie::Subscription.sync} skips are left out
      # @raise [Pay::Mollie::Error]
      def sync_subscriptions(**options)
        return [] unless processor_id?

        Pay::Mollie::Subscription.mollie_subscriptions(processor_id).filter_map do |mollie_subscription|
          Pay::Mollie::Subscription.sync(mollie_subscription.id, customer_id: processor_id, object: mollie_subscription)
        end
      end

      # The mandate a new subscription is charged on: the default payment method's, otherwise the
      # first valid mandate at Mollie. nil when the customer has none (or doesn't exist at Mollie).
      private def subscription_mandate_id
        return unless processor_id?
        return default_payment_method.processor_id if default_payment_method&.processor_id.present?

        ::Mollie::Customer::Mandate.all(customer_id: processor_id, limit: 250).find(&:valid?)&.id
      end

      # Adds `pay_subscription_id` to the Mollie subscription's metadata, so its payments link back
      # to the Pay subscription even after its `processor_id` changes. Mollie replaces the whole
      # metadata on update, so every key is sent. The subscription already exists and charges at
      # this point, so a failure here is logged rather than raised (raising could make the caller
      # start a second one); payments still link through `processor_id`.
      #
      # @return [Pay::Mollie::Subscription, nil] the subscription synced from the updated Mollie
      #   subscription, or nil when the update failed
      private def link_mollie_subscription(pay_subscription, metadata)
        return if pay_subscription.nil?

        updated = ::Mollie::Customer::Subscription.update(pay_subscription.processor_id,
          customer_id: processor_id, metadata: metadata.merge(pay_subscription_id: pay_subscription.id))
        Pay::Mollie::Subscription.sync(updated.id, customer_id: processor_id, object: updated)
      rescue ::Mollie::Exception, Pay::Mollie::Error => e
        Rails.logger.error "[Pay] Could not add pay_subscription_id to Mollie subscription #{pay_subscription.processor_id}: #{e.message}"
        nil
      end

      # (end of subscriptions)

      # == Checkout ([pay-mollie] 7: checkout and shared helpers; 8: setup mode; 10: payment mode)
      #

      # Starts a Mollie hosted checkout. Redirect the customer to the returned checkout's `url`:
      #
      #   checkout = current_user.payment_processor.checkout(mode: :subscription, plan: "basic_monthly")
      #   redirect_to checkout.url, allow_other_host: true, status: :see_other
      #
      # Mollie sends the customer back to `redirect_url` (default: the app's root URL) with
      # `mollie_payment_id=tr_…` added, which `Pay.sync(params)` understands.
      #
      # @param mode [Symbol] `:subscription` (a new subscription; [pay-mollie] 7) or `:setup`
      #   (add or replace the card; [pay-mollie] 8)
      # @param options [Hash] passed to the mode's checkout method
      # @return [Pay::Mollie::Checkout]
      # @raise [Pay::NotSupportedError] for `mode: :payment` and unknown modes
      # @raise [Pay::Mollie::Error]
      def checkout(mode: :subscription, **options)
        case mode.to_sym
        when :subscription then subscription_checkout(**options)
        when :setup then setup_checkout(**options)
        else raise Pay::NotSupportedError, "Mollie checkout mode #{mode.inspect} isn't supported; use :subscription or :setup"
        end
      end

      # -- Subscription checkout ([pay-mollie] 7: subscription_checkout, complete_subscription_checkout)
      #

      # Starts a new subscription through Mollie's hosted checkout; `checkout(mode: :subscription)`
      # calls it. The customer pays the first period (the plan's amount × quantity) by card in a
      # Mollie **first** payment, which also creates the card mandate. Once that payment is paid,
      # the webhook or the customer's return (`Pay.sync(params)`), whichever comes first, creates
      # the Mollie subscription through {#complete_subscription_checkout}; its first renewal is
      # one interval after the first payment.
      #
      # The payment's metadata (`pay_checkout: "subscription"`, `pay_name`, `pay_plan`,
      # `pay_quantity`) carries what the subscription needs.
      #
      # @example
      #   checkout = current_user.payment_processor.checkout(mode: :subscription, plan: "basic_monthly",
      #     redirect_url: checkout_returns_url)
      #   redirect_to checkout.url, allow_other_host: true, status: :see_other
      #
      # @param plan [String] the plan id, resolved with {Pay::Mollie.plan_for}
      # @param quantity [Integer] number of units (seats)
      # @param name [String] the name of the Pay subscription to create
      # @param redirect_url [String, nil] where Mollie sends the customer after paying (default: the
      #   app's root URL); `mollie_payment_id=tr_…` is added to it
      # @param cancel_url [String, nil] where Mollie sends a customer who cancels (default: Mollie
      #   uses `redirect_url`); `mollie_payment_id=tr_…` is added to it
      # @param locale [String, nil] the checkout's language, such as `"nl_NL"`
      # @param options [Hash]
      # @option options [String] :method the Mollie payment method (default `"creditcard"`, the
      #   only one v1 supports)
      # @return [Pay::Mollie::Checkout] redirect the customer to its `url`
      # @raise [Pay::Mollie::Error] when the plan is invalid or Mollie refuses the payment
      def subscription_checkout(plan:, quantity: 1, name: Pay.default_product_name, redirect_url: nil, cancel_url: nil, locale: nil, **options)
        mollie_plan = Pay::Mollie.plan_for(plan, quantity: quantity)

        create_first_payment(
          amount: mollie_plan.total_amount,
          currency: mollie_plan.currency,
          description: mollie_plan.description,
          metadata: {pay_checkout: "subscription", pay_name: name, pay_plan: mollie_plan.processor_plan, pay_quantity: mollie_plan.quantity},
          redirect_url: redirect_url,
          cancel_url: cancel_url,
          locale: locale,
          method: options[:method].presence || "creditcard"
        )
      end

      # Finishes a paid subscription checkout: creates the Mollie subscription on the payment's
      # mandate and records the first payment as a charge on it. {Pay::Mollie.complete_checkout}
      # calls it, from the webhook and from the return sync.
      #
      # Creates exactly one subscription per first payment, however often and however
      # concurrently it runs: it takes a row lock on this customer and looks for the subscription
      # whose `data["mollie_first_payment_id"]` is the payment, which it returns when found. Only
      # otherwise does it sync the mandate as a payment method, call {#subscribe} (on the
      # payment's mandate, with `start_date` one interval after the day the payment was paid) and
      # record the payment id, all under the lock. The charge is synced after the lock is released.
      #
      # @param payment [::Mollie::Payment] a paid first payment with `pay_checkout: "subscription"`
      #   metadata, belonging to this customer
      # @return [Pay::Mollie::Subscription, nil] nil when the payment isn't paid
      # @raise [ArgumentError] when the payment belongs to another Mollie customer
      # @raise [Pay::Mollie::Error] when the plan is invalid or Mollie refuses the subscription
      def complete_subscription_checkout(payment)
        raise ArgumentError, "Mollie payment #{payment.id} belongs to #{payment.customer_id.inspect}, not #{processor_id.inspect}" if payment.customer_id != processor_id
        return unless payment.paid?

        metadata = payment.metadata.to_h.stringify_keys
        name = metadata["pay_name"].presence || Pay.default_product_name
        mollie_plan = Pay::Mollie.plan_for(metadata["pay_plan"], quantity: Integer(metadata["pay_quantity"].to_s, exception: false) || 1)

        subscription = with_lock do
          subscription_for_first_payment(payment.id) || begin
            created = adopt_checkout_subscription(payment, name)
            created ||= begin
              payment_method = Pay::Mollie::PaymentMethod.sync(payment.mandate_id, customer_id: processor_id, customer: self) if payment.mandate_id.present?
              subscribe(
                name: name,
                plan: mollie_plan.processor_plan,
                quantity: mollie_plan.quantity,
                start_date: first_renewal_date(payment, mollie_plan),
                mandate_id: payment_method&.processor_id,
                metadata: {pay_first_payment_id: payment.id}
              )
            end
            created.update!(data: created.data.to_h.merge("mollie_first_payment_id" => payment.id))
            created
          end
        end

        # Outside the lock's transaction: the webhook may be creating the same charge right now,
        # and Charge.sync retries a duplicate insert, which a transaction would not survive.
        Pay::Mollie::Charge.sync(payment.id, object: payment)
        subscription
      end

      # The subscription a subscription checkout's first payment created, found by
      # `data["mollie_first_payment_id"]`. Filtered in Ruby rather than with a JSON query, so it
      # works on every database Pay supports; a customer has a handful of subscriptions.
      #
      # @api private
      # @param payment_id [String] the first payment's id (`tr_…`)
      # @return [Pay::Mollie::Subscription, nil]
      def subscription_for_first_payment(payment_id)
        return if payment_id.blank?

        Pay::Mollie::Subscription.where(customer: self).order(:id).detect do |subscription|
          subscription.data.to_h["mollie_first_payment_id"] == payment_id
        end
      end

      # A live Mollie subscription that an earlier completion of this checkout created (tagged with
      # `metadata.pay_first_payment_id`) but whose Pay subscription wasn't saved, for example
      # because the database transaction rolled back after Mollie had created it. Synced into a
      # Pay subscription instead of creating a second Mollie subscription, which would charge the
      # customer twice.
      #
      # @return [Pay::Mollie::Subscription, nil]
      private def adopt_checkout_subscription(payment, name)
        orphan = Pay::Mollie::Subscription.mollie_subscriptions(processor_id).find do |mollie_subscription|
          Pay::Mollie::Subscription::LIVE_STATUSES.include?(mollie_subscription.status) &&
            mollie_subscription.metadata.try(:pay_first_payment_id) == payment.id
        end
        return if orphan.nil?

        Rails.logger.warn "[Pay] Adopting Mollie subscription #{orphan.id} created earlier for checkout #{payment.id}"
        pay_subscription = Pay::Mollie::Subscription.sync(orphan.id, customer_id: processor_id, object: orphan, name: name)
        return if pay_subscription.nil?

        link_mollie_subscription(pay_subscription, orphan.metadata.to_h.symbolize_keys.except(:pay_subscription_id)) || pay_subscription
      end

      # The first renewal: one interval after the day the first payment was paid (in `Time.zone`),
      # so the first payment pays exactly one period even when the checkout is completed late
      # (Mollie retries webhooks for about a day). Never in the past.
      private def first_renewal_date(payment, mollie_plan)
        paid_on = (payment.paid_at || Time.current).in_time_zone.to_date
        [paid_on + mollie_plan.interval_duration, Date.current].max
      end

      # (end of subscription checkout)

      # -- Setup checkout ([pay-mollie] 8: setup_checkout, complete_setup_checkout)
      #

      # Starts a hosted checkout that adds or replaces the customer's card: a €0.00 card first
      # payment (Mollie allows zero-amount first payments for cards), so the customer isn't
      # charged. Once it is paid, {#complete_setup_checkout} makes the new card the default and
      # moves the customer's active subscriptions to it. Called by `checkout(mode: :setup)`.
      #
      # @example
      #   checkout = current_user.payment_processor.checkout(mode: :setup, redirect_url: billing_url)
      #   redirect_to checkout.url, allow_other_host: true, status: :see_other
      #
      # @param redirect_url [String, nil] where Mollie sends the customer afterwards (default root_url);
      #   `mollie_payment_id=tr_…` is added
      # @param cancel_url [String, nil] where Mollie sends a customer who cancels
      # @param locale [String, nil] such as `"nl_NL"`
      # @param options [Hash]
      # @option options [String] :currency the currency of the €0.00 payment; default: the currency
      #   of the customer's newest renewing subscription, else `"EUR"`
      # @option options [String] :description (`"Update payment method"`) shown on Mollie's checkout page
      # @return [Pay::Mollie::Checkout]
      # @raise [Pay::Mollie::Error]
      private def setup_checkout(redirect_url: nil, cancel_url: nil, locale: nil, **options)
        create_first_payment(
          amount: 0,
          currency: options[:currency].presence || setup_checkout_currency,
          description: options[:description].presence || "Update payment method",
          metadata: {pay_checkout: "setup"},
          redirect_url: redirect_url,
          cancel_url: cancel_url,
          locale: locale
        )
      end

      # Finishes a paid setup checkout: syncs the new mandate as a payment method and makes it the
      # default with {Pay::Mollie::PaymentMethod#make_default!}, which moves the customer's active
      # Mollie subscriptions to it. {Pay::Mollie.complete_checkout} calls this from the webhook and
      # from the return sync, whichever comes first. Safe to run twice.
      #
      # The €0.00 payment doesn't become a charge ({Pay::Mollie::Charge.sync} skips zero amounts).
      # Past due subscriptions keep their status: Mollie's own retries charge the new mandate, and
      # [pay-mollie] 9 marks them active again when a retry is paid.
      #
      # When the customer has meanwhile chosen a card whose mandate is newer than this one (a late
      # webhook of an older setup checkout), the new card is synced but not made the default.
      #
      # Mollie can report the payment `paid` a moment before its mandate turns from `pending` to
      # `valid`, and refuses to move subscriptions to a pending mandate. A pending mandate is
      # fetched again for up to {Pay::Mollie::CompleteSetupCheckoutJob.mandate_wait} seconds; when
      # it is still pending, {Pay::Mollie::CompleteSetupCheckoutJob} finishes the checkout later
      # and this returns nil.
      #
      # @api private
      # @param payment [::Mollie::Payment] the setup checkout's first payment
      # @param defer [Boolean] whether to hand a still pending mandate over to
      #   {Pay::Mollie::CompleteSetupCheckoutJob} (false: raise, as that job does to retry)
      # @return [Pay::Mollie::PaymentMethod, nil] the new payment method; nil when the payment isn't
      #   paid, has no mandate, belongs to another customer, the mandate is invalid or the mandate
      #   is still pending (finished later)
      # @raise [Pay::Mollie::Error]
      # @raise [Pay::Mollie::CompleteSetupCheckoutJob::MandatePending] with `defer: false`, while
      #   the mandate is pending
      def complete_setup_checkout(payment, defer: true)
        return unless payment.paid? && payment.mandate_id.present?
        return unless processor_id? && payment.customer_id == processor_id

        payment_method = Pay::Mollie::PaymentMethod.sync(payment.mandate_id, customer_id: processor_id, customer: self)
        payment_method = await_valid_mandate(payment_method) if payment_method && !payment_method.mandate_valid?
        return if payment_method.nil?

        unless payment_method.mandate_valid?
          message = "Mandate #{payment_method.processor_id} of setup checkout #{payment.id} is still #{payment_method.mandate_status.inspect}"
          raise Pay::Mollie::CompleteSetupCheckoutJob::MandatePending, message unless defer

          Rails.logger.info "[Pay] #{message}; finishing the checkout in the background"
          Pay::Mollie::CompleteSetupCheckoutJob.set(wait: Pay::Mollie::CompleteSetupCheckoutJob::RETRY_WAIT).perform_later(payment.id)
          return
        end

        chosen = payment_methods.find_by(processor_id: mollie_default_mandate_id) if mollie_default_mandate_id.present?
        if chosen && chosen != payment_method && chosen.mandate_created_time > payment_method.mandate_created_time
          Rails.logger.info "[Pay] Not making mandate #{payment_method.processor_id} the default: the newer #{chosen.processor_id} was chosen since"
          return payment_method
        end

        payment_method.make_default!
      end

      # Fetches a pending mandate again every half second, for up to
      # {Pay::Mollie::CompleteSetupCheckoutJob.mandate_wait} seconds or until it isn't pending.
      #
      # @return [Pay::Mollie::PaymentMethod, nil] the synced payment method; nil once the mandate is invalid
      private def await_valid_mandate(payment_method)
        (Pay::Mollie::CompleteSetupCheckoutJob.mandate_wait / 0.5).ceil.times do
          break if payment_method.nil? || payment_method.mandate_valid?

          sleep 0.5
          payment_method = Pay::Mollie::PaymentMethod.sync(payment_method.processor_id, customer_id: processor_id, customer: self)
        end
        payment_method
      end

      # The currency of the customer's newest renewing (active, trialing or past due) subscription:
      # from the synced Mollie subscription's amount, else from its plan. "EUR" without one.
      private def setup_checkout_currency
        subscriptions.where(status: Pay::Mollie::PaymentMethod::RENEWING_STATUSES).order(created_at: :desc).each do |subscription|
          currency = subscription.object.to_h.with_indifferent_access.dig(:amount, :currency).presence
          currency ||= begin
            Pay::Mollie.plan_for(subscription.processor_plan).currency if subscription.processor_plan.present?
          rescue Pay::Mollie::Error
            nil
          end
          return currency.upcase if currency.present?
        end
        "EUR"
      end

      # (end of setup checkout)

      # -- Shared checkout helpers

      # Creates a Mollie **first** payment for this customer (creating the Mollie customer first if
      # needed), the kind of payment that creates a mandate when it is paid, and points its
      # redirect URL back at the app with `mollie_payment_id=tr_…` added. Mollie doesn't add the
      # payment id to the redirect URL itself; the URL can be changed until the payment is final.
      #
      # @api private
      # @param amount [Integer] in subunits; 0 is allowed for card (a mandate without a charge)
      # @param currency [String]
      # @param description [String]
      # @param metadata [Hash] must include `pay_checkout` (`"subscription"`, `"setup"`, …), which
      #   tells {Pay::Mollie.complete_checkout} how to finish the checkout once it is paid
      # @param redirect_url [String, nil] where Mollie sends the customer afterwards; default root_url
      # @param cancel_url [String, nil] where Mollie sends a customer who cancels; default: Mollie
      #   uses redirect_url
      # @param locale [String, nil] such as `"nl_NL"`
      # @param method [String] the Mollie payment method; v1 supports `"creditcard"`
      # @return [Pay::Mollie::Checkout]
      # @raise [Pay::Mollie::Error]
      private def create_first_payment(amount:, currency:, description:, metadata:, redirect_url: nil, cancel_url: nil, locale: nil, method: "creditcard")
        raise ArgumentError, "metadata must include pay_checkout" if metadata.stringify_keys["pay_checkout"].blank?

        api_record unless processor_id?
        redirect_url ||= root_url

        payment = ::Mollie::Payment.create(
          customer_id: processor_id,
          sequence_type: "first",
          method: method,
          amount: Pay::Mollie::Amount.to_mollie(amount, currency),
          description: description,
          redirect_url: redirect_url,
          cancel_url: cancel_url,
          webhook_url: Pay::Mollie.webhook_url,
          locale: locale,
          metadata: metadata
        )

        urls = {redirect_url: Pay::Mollie.url_with_payment_id(redirect_url, payment.id)}
        urls[:cancel_url] = Pay::Mollie.url_with_payment_id(cancel_url, payment.id) if cancel_url
        updated = ::Mollie::Payment.update(payment.id, urls)

        Pay::Mollie::Checkout.new(id: payment.id, url: payment.checkout_url || updated.checkout_url, payment: updated)
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # (end of checkout)
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_customer, Pay::Mollie::Customer
