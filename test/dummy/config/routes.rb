# The dummy app's demo pages, for trying pay-mollie against Mollie test mode by hand
# (docs/development.md). Pay::Engine (and with it the Mollie webhook) is mounted at /pay.
Rails.application.routes.draw do
  root "plans#index"
  # The Mollie dashboard checks a URL by POSTing to it when you set up a webhook there
  post "/", to: proc { [200, {"content-type" => "text/plain"}, ["ok"]] }

  resource :session, only: %i[new create destroy]
  resources :checkouts, only: :create
  get "checkout/return", to: "checkout_returns#show", as: :checkout_return

  resource :billing, only: :show, controller: "billing" do
    post :sync
    post :reconcile
    post :update_card
  end

  resources :subscriptions, only: [] do
    member do
      post :cancel
      post :cancel_now
      post :resume
      post :swap
      post :change_quantity
      post :sync
    end
  end

  resources :charges, only: [] do
    post :refund, on: :member
  end

  resources :payment_methods, only: [] do
    post :make_default, on: :member
  end

  get "activity", to: "activity#index"
  post "activity/notify", to: "activity#notify", as: :activity_notify
end
