# Changelog

## Unreleased

## 0.1.0.alpha2

The first release published to RubyGems. The gem's code is the same as 0.1.0.alpha1, which was tagged but never published.

- Development: tested with minitest 6 and webmock 5; releases create the gem on RubyGems through a pending trusted publisher

## 0.1.0.alpha1

First release, an alpha: subscriptions paid by card through Mollie's hosted checkout.

- Requires Pay 13, mollie-api-ruby 4.19 or later 4.x, Rails 8.1 or later and Ruby 3.3 or later (Ruby 3.3, 3.4 and 4.0 are tested)
- Mollie as a Pay processor: configuration through credentials or the environment, `plan_resolver` for plan prices, Mollie customers
- Subscription checkout: `checkout(mode: :subscription)` starts a card first payment in Mollie's hosted checkout; the paid webhook or the customer's return creates exactly one Mollie subscription, one interval after the first payment. `Pay.sync(params)` handles `mollie_payment_id` on the return URL
- `subscribe` for customers that already have a valid mandate; `sync_subscriptions` and `sync!` map Mollie's statuses and periods to Pay
- Subscription lifecycle: `cancel` (grace period until the paid-through date), `cancel_now!`, `resume` (a new Mollie subscription from the old paid-through date), `swap` and `change_quantity` (from the next payment, without proration)
- A subscription canceled outside the app (Mollie dashboard, API) keeps access until the end of its paid-through day, like `cancel`
- Failed renewals: `past_due` with the failed payment recorded, one payment-failed email per failed payment, a `mollie.subscription.past_due` event, back to `active` when a later payment is paid. `Pay::Mollie::SyncSubscriptionsJob` reconciles subscriptions Mollie changed without a webhook
- Payment methods from Mollie card mandates: `sync_payment_methods`, `make_default!` moves active subscriptions to the mandate, `detach` revokes it
- Card updates: `checkout(mode: :setup)` starts a €0.00 card checkout; once it's paid, the new mandate becomes the default payment method and active subscriptions move to it. `CompleteSetupCheckoutJob` finishes the update when Mollie marks the mandate valid only later
- Charges: paid Mollie payments become charges (card brand and last 4 digits, subscription, refunded and charged-back amounts), with Pay's receipt email. `refund!` (full or partial) checks Mollie's `amountRemaining`; `amount_refunded` counts refunds from when they are created, as Stripe does
- Webhooks: a secret token in the URL, payments fetched from Mollie in the background, and `mollie.payment.*` events
