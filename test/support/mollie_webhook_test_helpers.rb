# Stand-ins for the methods the webhook dispatcher (Pay::Mollie::Webhooks::Notification) routes to.
# Replacing them lets the webhook tests test only the routing.
module MollieWebhookTestHelpers
  # The dispatcher's hooks by name: [receiver, method]
  WEBHOOK_HOOKS = {
    charge_sync: [Pay::Mollie::Charge, :sync],
    complete_checkout: [Pay::Mollie, :complete_checkout],
    subscription_sync: [Pay::Mollie::Subscription, :sync],
    handle_failed_payment: [Pay::Mollie, :handle_failed_payment],
    handle_paid_payment: [Pay::Mollie, :handle_paid_payment],
    payment_method_sync: [Pay::Mollie::PaymentMethod, :sync]
  }.freeze

  # Replaces every hook with a recorder for the duration of the block and returns the calls by
  # hook name, each as `[args, kwargs]`. Pass a callable per hook name to also run it.
  #
  # @example
  #   calls = record_webhook_hooks { Pay::Mollie::Webhooks::Notification.new.call({"id" => "tr_x"}) }
  #   calls[:charge_sync] # => [[["tr_x"], {object: #<Mollie::Payment …>}]]
  def record_webhook_hooks(**implementations, &block)
    calls = WEBHOOK_HOOKS.keys.index_with { [] }
    replace_webhook_hooks(WEBHOOK_HOOKS.to_a, calls, implementations, &block)
    calls
  end

  private

  def replace_webhook_hooks(hooks, calls, implementations, &block)
    return yield if hooks.empty?

    (name, (receiver, method)), *rest = hooks
    recorder = ->(*args, **kwargs) {
      calls[name] << [args, kwargs]
      implementations[name]&.call(*args, **kwargs)
    }
    receiver.stub(method, recorder) { replace_webhook_hooks(rest, calls, implementations, &block) }
  end
end
