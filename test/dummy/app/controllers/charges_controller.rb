class ChargesController < ApplicationController
  # Refunds the given amount in euros ("0,40" or "0.40"), or everything not refunded yet
  def refund
    charge = pay_customer.charges.find(params[:id])
    input = params[:amount].to_s.delete("€ ").tr(",", ".")
    amount = (BigDecimal(input) * 100).round.to_i if input.present?
    refund = charge.refund!(amount)
    redirect_to billing_path, notice: "Refund #{refund.id} (#{refund.status}) of €#{refund.amount.value}; the webhook updates the charge"
  rescue ArgumentError
    redirect_to billing_path, alert: "#{params[:amount].inspect} isn't an amount"
  end
end
