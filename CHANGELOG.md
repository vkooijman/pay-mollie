# Changelog

## Unreleased

- Register Mollie as a Pay 13 processor: configuration, webhook route, Mollie customers
- Charges: sync paid Mollie payments (card brand and last 4, subscription, refunded and charged-back amounts), receipt email on creation, `refund!`
- Payment methods from Mollie card mandates: `PaymentMethod.sync`, `Customer#sync_payment_methods`, `make_default!` moves active subscriptions to the mandate, `detach` revokes it
- Subscriptions: sync Mollie subscriptions into Pay (status mapping, current period, plan and quantity from metadata), `subscribe` for customers with a valid mandate, `sync_subscriptions`
