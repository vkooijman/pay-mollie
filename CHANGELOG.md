# Changelog

## Unreleased

- Register Mollie as a Pay 13 processor: configuration, webhook route, Mollie customers
- Payment methods from Mollie card mandates: `PaymentMethod.sync`, `Customer#sync_payment_methods`, `make_default!` moves active subscriptions to the mandate, `detach` revokes it
