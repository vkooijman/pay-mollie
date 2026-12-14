# Changelog

## Unreleased

- Register Mollie as a Pay 13 processor: configuration, webhook route, Mollie customers
- Receive Mollie webhooks (token in the URL, payment fetched in the background), sync Pay from them, and fire `mollie.payment.*` events
