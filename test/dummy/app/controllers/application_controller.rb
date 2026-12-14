class ApplicationController < ActionController::Base
  helper_method :current_user, :pay_customer

  before_action :require_user

  # Show what pay-mollie or Mollie refused on the page instead of an error screen
  rescue_from Pay::Error, ::Mollie::Exception, ActiveRecord::RecordInvalid do |error|
    Rails.logger.warn "[Demo] #{error.class}: #{error.message}"
    redirect_back_or_to root_path, alert: "#{error.class}: #{error.message}"
  end

  private

  def current_user
    @current_user ||= User.find_by(id: session[:user_id])
  end

  def require_user
    redirect_to new_session_path unless current_user
  end

  # The signed-in user's Pay customer. The Mollie customer is created on first use (checkout).
  def pay_customer
    @pay_customer ||= current_user.payment_processor || current_user.set_payment_processor(:mollie)
  end
end
