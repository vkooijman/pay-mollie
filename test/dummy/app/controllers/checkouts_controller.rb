# Starts a subscription through Mollie's hosted checkout ([pay-mollie] 7)
class CheckoutsController < ApplicationController
  def create
    checkout = pay_customer.checkout(
      mode: :subscription,
      plan: params.require(:plan),
      quantity: params[:quantity].to_i.clamp(1, 100),
      name: params[:name].presence || Pay.default_product_name,
      redirect_url: checkout_return_url,
      cancel_url: checkout_return_url
    )
    redirect_to checkout.url, allow_other_host: true
  end
end
