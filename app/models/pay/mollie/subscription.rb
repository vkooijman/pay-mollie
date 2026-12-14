module Pay
  module Mollie
    # A Mollie subscription. `processor_id` is the Mollie subscription id (`sub_…`); it changes when
    # a canceled subscription is resumed. Implemented by [pay-mollie] 5 and 6.
    class Subscription < Pay::Subscription
      extend Pay::Sync
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_subscription, Pay::Mollie::Subscription
