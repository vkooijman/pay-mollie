# Charges, receipts and refunds

A Mollie payment becomes a `Pay::Mollie::Charge` once it is **paid**; open, failed, expired and
canceled payments never do, and neither do €0.00 payments that only add a card. Syncing a payment
again updates its charge, so it is safe to repeat:

```ruby
charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS") # nil when unpaid or not a Pay customer's
charge.charged_to          # => "Mastercard (**** **** **** 6787)"
charge.amount_charged_back # => 0 (subunits taken back through chargebacks)
```

Pay's receipt email is sent once, when the charge is first created (`Pay.emails.receipt`).

```ruby
charge.refund!                                # refund what is left
charge.refund!(5_00, description: "Goodwill") # partial refund, in subunits
```

`refund!` refuses to refund more than Mollie's `amountRemaining`, asks Mollie for the refund,
syncs the charge from Mollie and sends Pay's refund email (`Pay.emails.refund`). It returns the
Mollie refund.

`amount_refunded` counts a refund from the moment it is created, as Stripe (and so Pay) does:
every refund of the payment that hasn't failed or been canceled, also while Mollie still has it
queued or pending. Mollie's own `amountRefunded` only counts refunds it has processed, which in
test mode can take a while. The payment's webhooks sync the charge again as refunds and
chargebacks progress, so a refund Mollie fails or cancels stops counting. Refunds made in the
Mollie dashboard count once their webhook arrives. `capture` and `authorize` raise
`Pay::NotSupportedError`.
