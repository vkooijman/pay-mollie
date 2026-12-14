# What arrived from Mollie (the events pay-mollie fires) and the emails Pay sent, both kept in
# memory by config/initializers/demo.rb, plus a way to handle a payment as a webhook would.
class ActivityController < ApplicationController
  def index
    @events = DemoActivity.events
    @mails = ActionMailer::Base.deliveries.last(25).reverse
    @webhook_url = begin
      Pay::Mollie.webhook_url.sub(/token=[^&]+/, "token=…")
    rescue Pay::Mollie::Error => e
      "not configured: #{e.message}"
    end
  end

  # Handles a payment exactly as its webhook would, without Mollie calling
  def notify
    id = params.require(:id).strip
    Pay::Mollie::Webhooks::Notification.new.call({"id" => id})
    redirect_to activity_path, notice: "Handled #{id} as a webhook notification"
  end
end
