module Pay
  module Mollie
    # Mollie's subscription intervals: `"<number> <unit>"`, where unit is day(s), week(s) or
    # month(s), up to one year (365 days, 52 weeks or 12 months).
    # @api private
    module Interval
      # `"<n> days"`, `"<n> weeks"` or `"<n> months"` (singular for 1)
      FORMAT = /\A(\d+) (days?|weeks?|months?)\z/
      # The longest interval Mollie accepts, per unit (one year)
      MAXIMUM = {"day" => 365, "week" => 52, "month" => 12}.freeze

      # @param interval [String] such as `"1 month"` or `"14 days"`
      # @return [Boolean]
      def self.valid?(interval)
        match = FORMAT.match(interval.to_s)
        return false unless match

        match[1].to_i.between?(1, MAXIMUM.fetch(match[2].delete_suffix("s")))
      end

      # @param interval [String] such as `"1 month"`
      # @return [ActiveSupport::Duration] such as `1.month`; adding it to a date handles month ends
      #   the way Rails does (Jan 31 + 1 month = Feb 28/29)
      # @raise [Pay::Mollie::Error] when the interval isn't in Mollie's format
      def self.parse(interval)
        raise Error, "Invalid Mollie interval #{interval.inspect}: use \"<n> days\", \"<n> weeks\" or \"<n> months\", at most one year" unless valid?(interval)

        count, unit = interval.split(" ")
        count.to_i.public_send(unit.delete_suffix("s"))
      end
    end
  end
end
