class PaymentMethodsController < ApplicationController
  def make_default
    payment_method = pay_customer.payment_methods.find(params[:id])
    payment_method.make_default!
    redirect_to billing_path, notice: "#{payment_method.processor_id} is the default and charges the subscriptions"
  end
end
