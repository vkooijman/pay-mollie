module Pay
  module Mollie
    # A Mollie mandate. `processor_id` is the mandate id (`mdt_…`). Implemented by [pay-mollie] 4.
    class PaymentMethod < Pay::PaymentMethod
      extend Pay::Sync
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_payment_method, Pay::Mollie::PaymentMethod
