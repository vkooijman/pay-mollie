module Pay
  module Mollie
    # Converts between Pay's amounts (Integers in the currency's subunits, such as cents) and
    # Mollie's amounts (a decimal string with exactly the currency's number of decimals).
    #
    # Pay stores currencies downcased (`"eur"`); Mollie wants them upcased (`"EUR"`).
    # @api private
    module Amount
      # @param subunits [Integer] such as 1999
      # @param currency [String, Symbol] ISO code, any case
      # @return [Hash] such as `{value: "19.99", currency: "EUR"}`
      def self.to_mollie(subunits, currency)
        raise ArgumentError, "currency can't be blank" if currency.blank?

        {
          value: Pay::Currency.from_subunit(Integer(subunits), currency: currency.to_s.downcase),
          currency: currency.to_s.upcase
        }
      end

      # @param amount [::Mollie::Amount, Hash] a Mollie amount (`value` and `currency`, string or symbol keys)
      # @return [Integer, nil] the amount in subunits, or nil when amount is nil
      def self.to_subunits(amount)
        return if amount.nil?

        value, currency = if amount.respond_to?(:value) && amount.respond_to?(:currency)
          [amount.value, amount.currency]
        else
          hash = amount.to_h.with_indifferent_access
          [hash[:value], hash[:currency]]
        end

        Pay::Currency.to_subunit(value.to_s, currency: currency.to_s.downcase)
      end
    end
  end
end
