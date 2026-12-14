# Changelog

## Unreleased

- Register Mollie as a Pay 13 processor: configuration, webhook route, Mollie customers
- Charges: sync paid Mollie payments (card brand and last 4, subscription, refunded and charged-back amounts), receipt email on creation, `refund!`
- Payment methods from Mollie card mandates: `PaymentMethod.sync`, `Customer#sync_payment_methods`, `make_default!` moves active subscriptions to the mandate, `detach` revokes it
- Subscriptions: sync Mollie subscriptions into Pay (status mapping, current period, plan and quantity from metadata), `subscribe` for customers with a valid mandate, `sync_subscriptions`
- Receive Mollie webhooks (token in the URL, payment fetched in the background), sync Pay from them, and fire `mollie.payment.*` events
- Subscription checkout: `checkout(mode: :subscription)` starts a card first payment in Mollie's hosted checkout; the paid webhook or the customer's return creates exactly one Mollie subscription, one interval after the first payment. `Pay.sync(params)` and `Pay::Mollie.sync_from_params` handle `mollie_payment_id` on the return URL
