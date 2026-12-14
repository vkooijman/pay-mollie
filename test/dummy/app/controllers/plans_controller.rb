class PlansController < ApplicationController
  def index
    @plans = DUMMY_PLANS
  end
end
