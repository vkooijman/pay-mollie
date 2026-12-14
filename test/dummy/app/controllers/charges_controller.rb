class ChargesController < ApplicationController
  # Refunds the given amount in euros, or everything not refunded yet
  def refund
    charge = pay_customer.charges.find(params[:id])
    amount = (BigDecimal(params[:amount]) * 100).round.to_i if params[:amount].present?
    refund = charge.refund!(amount)
    redirect_to billing_path, notice: "Refund #{refund.id} (#{refund.status}) of €#{refund.amount.value}; the webhook updates the charge"
  rescue ArgumentError
    redirect_to billing_path, alert: "#{params[:amount].inspect} isn't an amount"
  end
end
