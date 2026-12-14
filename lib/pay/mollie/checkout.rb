module Pay
  module Mollie
    # A started Mollie hosted checkout, as `Pay::Mollie::Customer#checkout` returns it. Redirect
    # the customer to {#url}.
    #
    # @!attribute [r] id
    #   @return [String] the Mollie payment id (`tr_…`)
    # @!attribute [r] url
    #   @return [String] Mollie's hosted checkout page for the payment
    # @!attribute [r] payment
    #   @return [::Mollie::Payment] the first payment
    Checkout = Struct.new(:id, :url, :payment)
  end
end
