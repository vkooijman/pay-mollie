module Pay
  module Mollie
    # Reconciles local Mollie subscriptions with Mollie. Schedule it daily.
    #
    # Mollie sends no webhook when a subscription itself changes: not when it cancels one after
    # its failed retries run out (or right away, for example when the payment method became
    # inactive), and not when someone cancels or changes one in the Mollie dashboard. Webhooks only
    # arrive for the payments a subscription generates, so without this job such changes show up
    # in Pay only at the next payment, or never.
    #
    # Syncs every Mollie subscription that isn't ended: status `active`, `trialing`, `past_due` or
    # `incomplete`, or on its grace period (`ends_at` in the future). Records whose status still
    # says `active` after their grace period ran out are included too, so the sync moves them to
    # `canceled`. Ended subscriptions (`canceled`) are skipped.
    #
    # Waits {sync_delay} seconds between Mollie calls to stay within Mollie's rate limits. A
    # subscription that fails to sync is logged and skipped; the job carries on with the next.
    #
    # @example Sync all Mollie subscriptions, or one Mollie customer's
    #   Pay::Mollie::SyncSubscriptionsJob.perform_later
    #   Pay::Mollie::SyncSubscriptionsJob.perform_later(customer_id: "cst_8wmqcHMN4U")
    class SyncSubscriptionsJob < Pay::ApplicationJob
      # Pay statuses of subscriptions that aren't ended
      # @api private
      STATUSES = %w[active trialing past_due incomplete].freeze

      # @!attribute [rw] sync_delay
      #   Seconds to wait between two Mollie calls (default 0.2). Set it to 0 in tests.
      #   @return [Numeric]
      class_attribute :sync_delay, default: 0.2

      # @param customer_id [String, nil] a Mollie customer id (`cst_…`, the Pay customer's
      #   `processor_id`) to sync only that customer's subscriptions; nil syncs all
      # @return [Hash{Symbol => Integer}] `synced` and `failed` counts
      def perform(customer_id: nil)
        synced = failed = 0

        self.class.subscriptions(customer_id: customer_id).find_each do |pay_subscription|
          sleep(sync_delay) if sync_delay.to_f.positive? && (synced + failed).positive?

          begin
            pay_subscription.sync!
            synced += 1
          rescue => e
            failed += 1
            Rails.logger.error "[Pay] Couldn't sync Mollie subscription #{pay_subscription.processor_id} (Pay subscription #{pay_subscription.id}): #{e.class}: #{e.message}"
          end
        end

        Rails.logger.info "[Pay] Synced #{synced} Mollie subscriptions#{" of customer #{customer_id}" if customer_id}, #{failed} failed"
        {synced: synced, failed: failed}
      end

      # The subscriptions the job syncs.
      #
      # @param customer_id [String, nil] a Mollie customer id (`cst_…`) to limit them to
      # @return [ActiveRecord::Relation<Pay::Mollie::Subscription>]
      # @api private
      def self.subscriptions(customer_id: nil)
        scope = Pay::Mollie::Subscription.joins(:customer).where(pay_customers: {processor: "mollie"})
        scope = scope.where(pay_customers: {processor_id: customer_id}) if customer_id.present?
        scope.where(status: STATUSES).or(scope.on_grace_period)
      end
    end
  end
end
