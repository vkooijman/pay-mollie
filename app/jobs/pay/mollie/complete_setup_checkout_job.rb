module Pay
  module Mollie
    # Finishes a paid setup checkout (card update) whose new mandate Mollie hadn't marked valid
    # yet when the webhook or the customer's return handled it.
    #
    # Mollie can report a card first payment as `paid` a moment before the mandate it created
    # turns from `pending` to `valid`, and refuses to move subscriptions to a pending mandate.
    # {Pay::Mollie::Customer#complete_setup_checkout} first waits up to {mandate_wait} seconds for
    # the mandate; when it is still pending after that, it enqueues this job, which tries again
    # every {RETRY_WAIT} until the mandate is valid (or invalid), for up to {ATTEMPTS} attempts.
    class CompleteSetupCheckoutJob < Pay::ApplicationJob
      # Raised while the setup checkout's mandate is still pending; the job retries on it
      class MandatePending < Pay::Mollie::Error; end

      # How long to wait between attempts while the mandate is still pending
      RETRY_WAIT = 30.seconds
      # How many times the job runs before it gives up (about 5 minutes)
      ATTEMPTS = 10

      retry_on MandatePending, wait: RETRY_WAIT, attempts: ATTEMPTS

      # @!attribute [rw] mandate_wait
      #   Seconds {Pay::Mollie::Customer#complete_setup_checkout} waits for a pending mandate
      #   before handing over to this job (default 5). Set it to 0 in tests.
      #   @return [Numeric]
      class_attribute :mandate_wait, default: 5

      # @param payment_id [String] the setup checkout's payment (`tr_…`)
      # @return [Pay::Mollie::PaymentMethod, nil]
      # @raise [MandatePending] (retried) while the mandate is pending
      def perform(payment_id)
        payment = ::Mollie::Payment.get(payment_id)
        pay_customer = Pay::Customer.find_by(processor: "mollie", processor_id: payment.customer_id) if payment.customer_id.present?
        pay_customer&.complete_setup_checkout(payment, defer: false)
      rescue ::Mollie::ResourceNotFoundError
        Rails.logger.info "[Pay] Not completing Mollie setup checkout #{payment_id}: Mollie doesn't know the payment"
        nil
      rescue ::Mollie::Exception => e
        raise Pay::Mollie::Error, e
      end
    end
  end
end
