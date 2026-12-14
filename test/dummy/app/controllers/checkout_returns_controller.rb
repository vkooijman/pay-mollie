# Where Mollie sends the customer back to, after paying or canceling. pay-mollie adds
# mollie_payment_id to the URL; Pay.sync finishes the checkout if the webhook hasn't yet.
class CheckoutReturnsController < ApplicationController
  def show
    @payment_id = params[:mollie_payment_id]
    @result = Pay.sync(params)
    # The id in the URL can be tampered with: only show what belongs to the signed-in user
    @owned = case @result
    when Pay::Subscription, Pay::Charge, Pay::PaymentMethod then @result.customer == pay_customer
    when ::Mollie::Payment then @result.customer_id == pay_customer.processor_id
    else false
    end
  end
end
