# Signing in is just picking a user: the demo has no passwords.
class SessionsController < ApplicationController
  skip_before_action :require_user

  def new
    @users = User.order(:email)
  end

  def create
    user = User.find_or_create_by!(email: params.require(:email).strip.downcase)
    user.update!(name: params[:name]) if params[:name].present?
    session[:user_id] = user.id
    redirect_to root_path, notice: "Signed in as #{user.email}"
  end

  def destroy
    reset_session
    redirect_to new_session_path
  end
end
