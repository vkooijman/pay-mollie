class BillingController < ApplicationController
  def show
    @subscriptions = pay_customer.subscriptions.order(created_at: :desc)
    @payment_methods = pay_customer.payment_methods.order(default: :desc, created_at: :desc)
    @charges = pay_customer.charges.order(created_at: :desc).includes(:subscription)
  end

  # Pulls the customer's subscriptions and mandates from Mollie
  def sync
    pay_customer.sync_subscriptions
    pay_customer.sync_payment_methods
    redirect_to billing_path, notice: "Synced subscriptions and payment methods from Mollie"
  end

  # Runs the reconciliation job for this customer only, as a cron job would for everyone
  def reconcile
    result = Pay::Mollie::SyncSubscriptionsJob.perform_now(customer_id: pay_customer.processor_id)
    redirect_to billing_path, notice: "Reconciliation job: #{result.inspect}"
  end

  # Update the card through a €0.00 setup checkout ([pay-mollie] 8)
  def update_card
    checkout = pay_customer.checkout(mode: :setup, redirect_url: checkout_return_url, cancel_url: checkout_return_url)
    redirect_to checkout.url, allow_other_host: true
  end
end
