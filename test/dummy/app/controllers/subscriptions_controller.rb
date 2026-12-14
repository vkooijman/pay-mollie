class SubscriptionsController < ApplicationController
  before_action :set_subscription

  def cancel
    @subscription.cancel
    done "Canceled; active until #{@subscription.ends_at}"
  end

  def cancel_now
    @subscription.cancel_now!
    done "Canceled immediately"
  end

  def resume
    @subscription.resume
    done "Resumed"
  end

  def swap
    @subscription.swap(params.require(:plan))
    done "Swapped to #{@subscription.processor_plan}"
  end

  def change_quantity
    @subscription.change_quantity(params.require(:quantity).to_i)
    done "Quantity is now #{@subscription.quantity}"
  end

  def sync
    @subscription.sync!
    done "Synced from Mollie"
  end

  private

  def set_subscription
    @subscription = pay_customer.subscriptions.find(params[:id])
  end

  def done(message)
    redirect_to billing_path, notice: "#{@subscription.processor_id}: #{message}"
  end
end
