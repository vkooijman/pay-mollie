# Changelog

## Unreleased

- Requires Rails 8.1 or later and Ruby 3.3 or later (Ruby 3.3, 3.4 and 4.0 are tested)
- Register Mollie as a Pay 13 processor: configuration, webhook route, Mollie customers
- Charges: sync paid Mollie payments (card brand and last 4, subscription, refunded and charged-back amounts), receipt email on creation, `refund!`
- `amount_refunded` counts refunds from when they are created (queued, pending, processing or refunded), as Stripe does; `refund!` checks Mollie's `amountRemaining`
- Payment methods from Mollie card mandates: `PaymentMethod.sync`, `Customer#sync_payment_methods`, `make_default!` moves active subscriptions to the mandate, `detach` revokes it
- Subscriptions: sync Mollie subscriptions into Pay (status mapping, current period, plan and quantity from metadata), `subscribe` for customers with a valid mandate, `sync_subscriptions`
- A subscription canceled outside the app (Mollie dashboard, API) keeps access until the end of its paid-through day, like `cancel`
- Subscription lifecycle: `cancel` (grace period until the paid-through date), `cancel_now!`, `resume` (a new Mollie subscription from the old paid-through date), `swap` and `change_quantity` (from the next payment, no proration)
- Receive Mollie webhooks (token in the URL, payment fetched in the background), sync Pay from them, and fire `mollie.payment.*` events
- Update a customer's card: `checkout(mode: :setup)` starts a €0.00 card checkout; once paid, the new mandate becomes the default payment method and active subscriptions move to it (no charge is recorded)
- A setup checkout whose mandate Mollie hasn't marked valid yet is finished once it is (`CompleteSetupCheckoutJob`)
- Failed renewals: `past_due` with the failed payment recorded, one payment-failed email per failed payment, `mollie.subscription.past_due` event, back to `active` when a later payment is paid; `Pay::Mollie::SyncSubscriptionsJob` reconciles subscriptions Mollie changed without a webhook
- Subscription checkout: `checkout(mode: :subscription)` starts a card first payment in Mollie's hosted checkout; the paid webhook or the customer's return creates exactly one Mollie subscription, one interval after the first payment. `Pay.sync(params)` and `Pay::Mollie.sync_from_params` handle `mollie_payment_id` on the return URL
