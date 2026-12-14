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
      # (end of subscriptions)

      # == Checkout ([pay-mollie] 7: checkout and shared helpers; 8: setup mode; 10: payment mode)
      #
      # (end of checkout)
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_customer, Pay::Mollie::Customer
