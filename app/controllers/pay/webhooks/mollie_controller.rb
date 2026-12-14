module Pay
  module Webhooks
    # Receives Mollie's webhooks. Implemented by [pay-mollie] 2; until then every call is
    # rejected with 400.
    class MollieController < BaseController
      private

      def verified_event
        raise Pay::Mollie::Error, "Mollie webhooks are not implemented yet"
      end

      def event_type(event)
        "notification"
      end
    end
  end
end
