# Stand-ins for the methods the webhook dispatcher (Pay::Mollie::Webhooks::Notification) routes to.
# They belong to other issues ([pay-mollie] 3, 4, 5, 7 and 9) and may not exist yet; these helpers
# replace them whether or not they exist, so webhook tests only test the routing.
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

  # Makes the hooks look undefined (`respond_to?` is false), as they are until their issues land.
  def without_webhook_hooks(&block)
    by_receiver = WEBHOOK_HOOKS.values.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    hide_methods(by_receiver.to_a, &block)
  end

  private

  def replace_webhook_hooks(hooks, calls, implementations, &block)
    return yield if hooks.empty?

    (name, (receiver, method)), *rest = hooks
    recorder = ->(*args, **kwargs) {
      calls[name] << [args, kwargs]
      implementations[name]&.call(*args, **kwargs)
    }
    with_singleton_method(receiver, method, recorder) { replace_webhook_hooks(rest, calls, implementations, &block) }
  end

  # Defines (or stubs, once the method exists) a singleton method for the duration of the block.
  def with_singleton_method(receiver, method, callable, &block)
    if receiver.respond_to?(method)
      receiver.stub(method, callable, &block)
    else
      receiver.define_singleton_method(method) { |*args, **kwargs| callable.call(*args, **kwargs) }
      begin
        yield
      ensure
        receiver.singleton_class.remove_method(method)
      end
    end
  end

  # One respond_to? stub per receiver: Minitest can't nest stubs of the same method on one object.
  def hide_methods(receivers, &block)
    return yield if receivers.empty?

    (receiver, methods), *rest = receivers
    original = receiver.method(:respond_to?)
    receiver.stub(:respond_to?, ->(name, *args) { !methods.include?(name.to_sym) && original.call(name, *args) }) do
      hide_methods(rest, &block)
    end
  end
end
