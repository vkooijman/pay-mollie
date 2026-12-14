module Pay
  module Mollie
    # Plugs Mollie into Pay. Pay has no plugin API for processors, so this engine:
    #
    # - autoloads `app/` (the `Pay::Mollie::*` models and `Pay::Webhooks::MollieController`);
    # - adds `POST webhooks/mollie` to Pay's own routes, so the route lives wherever the app
    #   mounts Pay (`Pay.routes_path`, or the app's own `mount Pay::Engine` when
    #   `Pay.automount_routes` is false);
    # - adds `mollie` scopes and `mollie?` predicates to Pay's models, like Pay's own processors;
    # - configures mollie-api-ruby and subscribes the webhook handlers when Mollie is enabled.
    #
    # Mollie is enabled with `Pay.enabled_processors << :mollie`, usually in
    # `config/initializers/pay.rb`. Pay's own processors check this in `before_initialize`, which
    # runs before the app's initializers; pay-mollie checks it later so that initializer counts.
    # @api private
    class Engine < ::Rails::Engine
      engine_name "pay_mollie"

      initializer "pay_mollie.routes" do
        # Appended blocks are evaluated each time Pay's routes are (re)drawn, after Pay's own
        # routes file, so `enabled?` is checked once the app's initializers have run.
        Pay::Engine.routes.append do
          post "webhooks/mollie", to: "pay/webhooks/mollie#create", as: :webhooks_mollie if Pay::Mollie.enabled?
        end
      end

      initializer "pay_mollie.load_hooks" do
        ActiveSupport.on_load(:pay_customer) do
          class_eval <<~RUBY, __FILE__, __LINE__ + 1
            scope :mollie, -> { where(processor: "mollie") }

            def mollie?
              processor == "mollie"
            end
          RUBY
        end

        %i[pay_charge pay_subscription].each do |hook|
          ActiveSupport.on_load(hook) do
            class_eval <<~RUBY, __FILE__, __LINE__ + 1
              scope :mollie, -> { joins(:customer).where(pay_customers: {processor: "mollie"}) }

              def mollie?
                customer.processor == "mollie"
              end
            RUBY
          end
        end

        ActiveSupport.on_load(:before_ractorize) { Pay::Mollie.freeze_credentials }
      end

      config.after_initialize do
        Pay::Mollie.configure_webhooks if Pay::Mollie.enabled?
      end

      config.to_prepare do
        Pay::Mollie.setup if Pay::Mollie.enabled?
      end
    end
  end
end
