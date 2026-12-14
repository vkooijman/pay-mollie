module Pay
  module Mollie
    # A paid Mollie payment. `processor_id` is the Mollie payment id (`tr_…`).
    # Implemented by [pay-mollie] 3.
    class Charge < Pay::Charge
      extend Pay::Sync
    end
  end
end

ActiveSupport.run_load_hooks :pay_mollie_charge, Pay::Mollie::Charge
