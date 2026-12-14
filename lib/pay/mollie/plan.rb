module Pay
  module Mollie
    # The price of a plan, as {Pay::Mollie.plan_resolver} returns it, combined with a quantity.
    # Built by {Pay::Mollie.plan_for}.
    #
    # @!attribute [r] processor_plan
    #   @return [String] the plan id (`Pay::Subscription#processor_plan`)
    # @!attribute [r] amount
    #   @return [Integer] price of one unit, in subunits (such as cents)
    # @!attribute [r] currency
    #   @return [String] ISO code, downcased as Pay stores it
    # @!attribute [r] interval
    #   @return [String] Mollie's interval, such as `"1 month"`
    # @!attribute [r] description
    #   @return [String]
    # @!attribute [r] quantity
    #   @return [Integer] number of units, at least 1
    Plan = Data.define(:processor_plan, :amount, :currency, :interval, :description, :quantity) do
      # Checks what the plan resolver returned and builds a Plan.
      #
      # @param processor_plan [String]
      # @param attributes [Hash, #to_h] `amount`, `currency`, `interval` and `description`
      # @param quantity [Integer]
      # @return [Pay::Mollie::Plan]
      # @raise [Pay::Mollie::Error] when an attribute is missing or invalid
      def self.build(processor_plan, attributes, quantity: 1)
        attrs = attributes.to_h.with_indifferent_access
        problem = ->(text) { raise Pay::Mollie::Error, "Plan #{processor_plan.inspect}: #{text} (from Pay::Mollie.plan_resolver)" }

        amount = attrs[:amount]
        problem.call("amount must be an Integer in subunits (such as cents), got #{amount.inspect}") unless amount.is_a?(Integer) && amount.positive?

        currency = attrs[:currency].to_s
        problem.call("currency must be an ISO code such as \"EUR\", got #{attrs[:currency].inspect}") unless currency.match?(/\A[a-zA-Z]{3}\z/)

        interval = attrs[:interval].to_s
        problem.call("interval must be \"<n> days\", \"<n> weeks\" or \"<n> months\", at most one year, got #{attrs[:interval].inspect}") unless Pay::Mollie::Interval.valid?(interval)

        description = attrs[:description].to_s
        problem.call("description can't be blank") if description.blank?

        quantity = Integer(quantity, exception: false)
        problem.call("quantity must be an Integer of at least 1") unless quantity && quantity >= 1

        new(processor_plan: processor_plan.to_s, amount: amount, currency: currency.downcase,
          interval: interval, description: description, quantity: quantity)
      end

      # @return [Integer] amount × quantity, in subunits
      def total_amount
        amount * quantity
      end

      # @return [Hash] {total_amount} as a Mollie amount, such as `{value: "19.99", currency: "EUR"}`
      def mollie_amount
        Pay::Mollie::Amount.to_mollie(total_amount, currency)
      end

      # @return [ActiveSupport::Duration] the interval as a duration, such as `1.month`
      def interval_duration
        Pay::Mollie::Interval.parse(interval)
      end
    end
  end
end
