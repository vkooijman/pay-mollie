# Customers and payment methods (mandates)

## Customers

```ruby
user.set_payment_processor(:mollie)
user.payment_processor.api_record # creates (or fetches) the Mollie customer
```

The Mollie customer (`cst_…`) gets the owner's name and email and `metadata.pay_customer_id`.
When the owner's email changes, Pay's `CustomerSyncJob` updates the Mollie customer.

Payment methods are Mollie mandates, created by a paid first payment through Mollie's hosted
checkout; `add_payment_method` and `update_payment_method` raise `Pay::NotSupportedError`.

## Mandates as payment methods

Each Mollie mandate (`mdt_…`) is a `Pay::Mollie::PaymentMethod`. For card mandates it has
`payment_method_type` `"card"`, `brand`, `last4`, `exp_month` and `exp_year`.

```ruby
pay_customer = user.payment_processor
pay_customer.sync_payment_methods     # mirror the customer's mandates; removes revoked ones
pay_customer.default_payment_method   # the default mandate

payment_method.make_default!          # active Mollie subscriptions move to this mandate
payment_method.detach                 # revokes the mandate at Mollie
Pay::Mollie::PaymentMethod.sync("mdt_…", customer_id: "cst_…")
```

- **Default:** the mandate chosen with `make_default!` (kept in the customer's
  `data["mollie_default_mandate_id"]`) stays the default; without a choice, the most recently
  created valid mandate is. Valid and pending mandates are kept; invalid (revoked) ones are removed.
- **`make_default!`** PATCHes every *active* Mollie subscription of the customer to the mandate, so
  renewals charge that card. Subscriptions in another state are left alone.
- **`detach`** raises `Pay::Mollie::Error` when the mandate is the customer's only valid one and a
  subscription still renews (an active, trialing or past due Pay subscription that isn't
  cancelled): Mollie could no longer charge it. Add another card first.

## Updating a customer's card

Mollie only creates a mandate through a paid first payment, so a customer adds or replaces a card
(expired, lost, another card) on Mollie's hosted checkout. `checkout(mode: :setup)` creates a
**€0.00** card first payment, so the customer isn't charged:

```ruby
class PaymentMethodsController < ApplicationController
  # Send the customer to Mollie's checkout to enter the new card
  def create
    checkout = current_user.payment_processor.checkout(
      mode: :setup,
      redirect_url: completed_payment_methods_url, # Mollie adds ?mollie_payment_id=tr_…
      cancel_url: billing_url,
      locale: "nl_NL"
    )
    redirect_to checkout.url, allow_other_host: true, status: :see_other
  end

  # Mollie sends the customer back here
  def completed
    payment_method = Pay.sync(params) # the new Pay::Mollie::PaymentMethod once the payment is paid
    if payment_method.is_a?(Pay::PaymentMethod)
      redirect_to billing_path, notice: "Your card ending in #{payment_method.last4} is now used for your subscriptions."
    else
      redirect_to billing_path, notice: "We're processing your card. This can take a moment."
    end
  end
end
```

- **Currency:** pass `currency:`; otherwise the €0.00 payment uses the currency of the customer's
  newest active, trialing or past due subscription, else EUR. `description:` replaces the default
  "Update payment method" shown on the checkout page.
- **When it is paid** (on the webhook or on `Pay.sync(params)`, whichever comes first), pay-mollie
  syncs the new mandate as a `Pay::Mollie::PaymentMethod` and calls `make_default!` on it, which
  moves every active Mollie subscription of the customer to the new mandate. Doing it twice
  changes nothing. If the customer chose an even newer card in the meantime, that card stays the
  default.
- **A mandate that isn't valid yet:** Mollie can report the payment paid a moment before the new
  mandate turns from `pending` to `valid`, and won't move subscriptions to a pending mandate.
  pay-mollie then fetches the mandate again for up to
  `Pay::Mollie::CompleteSetupCheckoutJob.mandate_wait` seconds (default 5); if it is still pending,
  `Pay.sync(params)` returns the paid `::Mollie::Payment` (show "processing") and
  `Pay::Mollie::CompleteSetupCheckoutJob` finishes the update in the background. Run an Active Job
  backend for it.
- **No charge:** the €0.00 payment does not become a `Pay::Charge`.
- **Past due subscriptions** keep their status. Mollie retries a failed renewal on the
  subscription's mandate, which is now the new card; when a retry is paid, the subscription
  becomes active again (see [Failed renewals](subscriptions.md#failed-renewals)).
- An abandoned or failed checkout changes nothing: the old card stays the default.
