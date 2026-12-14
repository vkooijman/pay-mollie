module Pay
  module Mollie
    # A Mollie mandate. `processor_id` is the mandate id (`mdt_…`).
    #
    # A paid first payment creates a mandate. pay-mollie mirrors a customer's `valid` and `pending`
    # mandates as payment methods and removes `invalid` (revoked) ones.
    #
    # Default rule: the mandate the customer chose with {#make_default!} (stored in the customer's
    # `data` as `mollie_default_mandate_id`) is the default while it exists; without a choice, the
    # most recently created valid mandate is. At most one payment method of a customer is default.
    class PaymentMethod < Pay::PaymentMethod
      extend Pay::Sync

      # Mollie method names that Pay calls something else
      # @api private
      PAYMENT_METHOD_TYPES = {"creditcard" => "card"}.freeze

      # Pay subscription statuses that Mollie still charges (see {#detach})
      # @api private
      RENEWING_STATUSES = %w[active trialing past_due].freeze

      # @!attribute mandate_status
      #   The Mollie mandate status when last synced: `"valid"` or `"pending"`.
      #   @return [String, nil]
      # @!attribute mandate_created_at
      #   When Mollie created the mandate (ISO 8601); decides which mandate is the newest.
      #   @return [String, nil]
      #   @api private
      store_accessor :data, :mandate_status, :mandate_created_at

      # Syncs a Mollie mandate into a payment method. Safe to run twice.
      #
      # A `valid` or `pending` mandate is created or updated; an `invalid` one is removed. A mandate
      # response has no customer id, so the customer comes from `customer_id`.
      #
      # @param mandate_id [String] the Mollie mandate id (`mdt_…`)
      # @param customer_id [String] the Mollie customer id (`cst_…`) the mandate belongs to
      # @param object [::Mollie::Customer::Mandate, nil] the mandate, when the caller already fetched it
      # @param customer [Pay::Mollie::Customer, nil] the Pay customer, when the caller already has it
      # @param retries [Integer] retries when a concurrent sync creates the same record
      # @return [Pay::Mollie::PaymentMethod, nil] nil when the customer is unknown or the mandate is invalid
      # @raise [Pay::Mollie::Error]
      def self.sync(mandate_id, customer_id:, object: nil, customer: nil, retries: 1)
        return unless (pay_customer = find_pay_customer(customer_id, customer: customer))

        sync_with_retries(retries: retries) do
          mandate = object || ::Mollie::Customer::Mandate.get(mandate_id, customer_id: customer_id)

          if mandate.invalid?
            remove(pay_customer, mandate.id)
            return
          end

          payment_method = pay_customer.payment_methods.where(processor_id: mandate.id).first_or_initialize
          payment_method.update!(extract_attributes(mandate))
          refresh_default(pay_customer)
          payment_method.reload
        end
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # The payment method attributes of a Mollie mandate (all but `default`).
      #
      # @param mandate [::Mollie::Customer::Mandate]
      # @return [Hash] `payment_method_type` (`"card"` for `creditcard`, else Mollie's method),
      #   `brand`, `last4`, `exp_month`, `exp_year`, `mandate_status`, `mandate_created_at`
      # @api private
      def self.extract_attributes(mandate)
        details = mandate.details
        expiry = details&.card_expiry_date.to_s.match(/\A(\d{4})-(\d{2})/)

        {
          payment_method_type: PAYMENT_METHOD_TYPES.fetch(mandate.method.to_s, mandate.method),
          brand: details&.card_label,
          last4: details&.card_number&.to_s&.last(4),
          exp_month: expiry && expiry[2].to_i.to_s,
          exp_year: expiry && expiry[1],
          mandate_status: mandate.status,
          mandate_created_at: mandate.created_at&.utc&.iso8601
        }
      end

      # Removes the payment method of a mandate that is gone or invalid, forgets it as the
      # customer's chosen default and applies the default rule again.
      #
      # @api private
      # @param pay_customer [Pay::Mollie::Customer]
      # @param mandate_ids [String, Array<String>]
      # @return [void]
      def self.remove(pay_customer, mandate_ids)
        mandate_ids = Array(mandate_ids)
        pay_customer.payment_methods.where(processor_id: mandate_ids).destroy_all
        pay_customer.update!(mollie_default_mandate_id: nil) if mandate_ids.include?(pay_customer.mollie_default_mandate_id)
        refresh_default(pay_customer)
      end

      # Sets the `default` flags of a customer's payment methods by the default rule: the chosen
      # mandate if it is still there, otherwise the newest valid one.
      #
      # @api private
      # @param pay_customer [Pay::Mollie::Customer]
      # @return [Pay::Mollie::PaymentMethod, nil] the default payment method
      def self.refresh_default(pay_customer)
        payment_methods = pay_customer.payment_methods.reload.to_a
        default = payment_methods.find { |payment_method| payment_method.processor_id == pay_customer.mollie_default_mandate_id }
        default ||= payment_methods.select(&:mandate_valid?).max_by { |payment_method| [payment_method.mandate_created_time, payment_method.id] }

        # Like Stripe::Customer#save_payment_method: the others stop being default first
        pay_customer.payment_methods.where.not(id: default&.id).where(default: [true, nil]).update_all(default: false)
        pay_customer.payment_methods.where(id: default.id).update_all(default: true) if default
        pay_customer.reset_default_payment_method
        default
      end

      # Every item of a Mollie list, following its `next` links page by page.
      #
      # @api private
      # @param list [::Mollie::List] the first page
      # @return [Array]
      def self.all_pages(list)
        items = []
        loop do
          items.concat(list.to_a)
          break if list.links.blank? || list.links["next"].blank?

          list = list.next
        end
        items
      end

      # Fetches the Mollie mandate.
      #
      # @return [::Mollie::Customer::Mandate]
      # @raise [Pay::Mollie::Error]
      def api_record
        ::Mollie::Customer::Mandate.get(processor_id, customer_id: mollie_customer_id)
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Makes this mandate the customer's default payment method. Safe to run twice.
      #
      # First moves every **active** Mollie subscription of the customer to this mandate
      # (`mandateId`; the local subscriptions' `payment_method_id` follows); subscriptions already
      # on it are left alone. Then records the choice in the customer's `data`
      # (`mollie_default_mandate_id`), so later syncs keep it, and flips the local `default` flags.
      #
      # @return [Pay::Mollie::PaymentMethod] self
      # @raise [Pay::Mollie::Error] when Mollie rejects a call; the local choice is then unchanged
      def make_default!
        customer_id = mollie_customer_id
        mollie_subscriptions = self.class.all_pages(::Mollie::Customer::Subscription.all(customer_id: customer_id, limit: 250))
        moved = mollie_subscriptions.filter_map do |subscription|
          next unless subscription.active? && subscription.mandate_id != processor_id

          ::Mollie::Customer::Subscription.update(subscription.id, customer_id: customer_id, mandate_id: processor_id)
          subscription.id
        end
        customer.subscriptions.where(processor_id: moved).update_all(payment_method_id: processor_id, updated_at: Time.current) if moved.any?

        customer.update!(mollie_default_mandate_id: processor_id)
        self.class.refresh_default(customer)
        reload
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # Revokes the mandate at Mollie, then removes this payment method.
      #
      # Refuses while this is the customer's only valid mandate and a subscription still renews (a
      # Pay subscription that is active, trialing or past due and not cancelled): Mollie could no
      # longer charge it. A mandate that is already gone at Mollie is removed locally.
      #
      # @return [true]
      # @raise [Pay::Mollie::Error] when refused, or when Mollie rejects the call
      def detach
        if only_valid_mandate? && customer.subscriptions.where(status: RENEWING_STATUSES, ends_at: nil).exists?
          raise Pay::Mollie::Error, "Can't remove the only valid payment method while a subscription renews: add another card first"
        end

        begin
          ::Mollie::Customer::Mandate.delete(processor_id, customer_id: mollie_customer_id)
        rescue ::Mollie::ResourceNotFoundError
          # Already revoked or deleted at Mollie
        end
        self.class.remove(customer, processor_id)
        true
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end

      # @return [Boolean] whether the mandate was valid when last synced
      def mandate_valid?
        mandate_status == "valid"
      end

      # @api private
      # @return [Time] when Mollie created the mandate, else when this record was created
      def mandate_created_time
        (mandate_created_at.present? && Time.zone.parse(mandate_created_at)) || created_at
      end

      private

      # Without a customer id mollie-api-ruby would call the organisation-wide endpoints
      def mollie_customer_id
        customer.processor_id.presence || raise(Pay::Mollie::Error, "Pay customer #{customer.id} has no Mollie customer id")
      end

      def only_valid_mandate?
        mandate_valid? && customer.payment_methods.where.not(id: id).none?(&:mandate_valid?)
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_payment_method, Pay::Mollie::PaymentMethod
