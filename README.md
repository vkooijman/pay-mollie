# pay-mollie

[Mollie](https://www.mollie.com) as a payment processor for [Pay](https://github.com/pay-rails/pay).

> **Status: work in progress.** Not released yet. The first version (0.1.0) will support
> subscriptions paid by card through Mollie's hosted checkout.

pay-mollie uses Mollie's official Ruby client, [mollie-api-ruby](https://github.com/mollie/mollie-api-ruby),
for every call to Mollie.

## Requirements

- Pay 13 (`>= 13.0, < 14`)
- mollie-api-ruby 4.19 or later 4.x
- Rails 7.1 or later, Ruby 3.2 or later

## Installation

```ruby
# Gemfile
gem "pay", "~> 13.0"
gem "pay-mollie"
```

Install Pay as described in [its docs](https://github.com/pay-rails/pay/blob/main/docs/1_installation.md)
(migrations, `pay_customer` on your billable model).

## Configuration

### Credentials

| Setting | Environment variable | Credentials |
| --- | --- | --- |
| API key (`test_…` or `live_…`) | `MOLLIE_API_KEY` | `mollie.api_key` |
| Webhook token (a long random secret you choose) | `MOLLIE_WEBHOOK_TOKEN` | `mollie.webhook_token` |

Like Pay's other processors, credentials can also be scoped per environment
(`production.mollie.api_key`).

Generate a webhook token with `bin/rails secret`. Mollie's classic webhooks are not signed, so
pay-mollie puts this token in the webhook URL and rejects calls without it.

### Enable the processor and describe your plans

Mollie has no plans or prices: every subscription carries its own amount and interval. Tell
pay-mollie what each of your plan ids costs with a `plan_resolver`:

```ruby
# config/initializers/pay.rb
Pay.setup do |config|
  config.enabled_processors << :mollie
end

Pay::Mollie.plan_resolver = ->(processor_plan) {
  plan = Plan.find_by!(mollie_id: processor_plan)
  {
    amount: plan.price_cents,     # Integer, in subunits (cents), for one unit (seat)
    currency: "EUR",
    interval: "1 month",          # Mollie's format: "<n> days", "<n> weeks" or "<n> months", at most a year
    description: plan.name
  }
}
```

The resolver is called with the plan id you pass to Pay (`checkout(plan: "basic_monthly")`) and
for the `processor_plan` stored on subscriptions. Quantities multiply the amount.

### Webhook URL

pay-mollie adds `POST /pay/webhooks/mollie` to Pay's routes, so it follows `Pay.routes_path` (and
your own `mount Pay::Engine` when `Pay.automount_routes` is false). Every payment and subscription
pay-mollie creates gets the webhook URL, including the token, so there is nothing to configure in
the Mollie dashboard.

The host comes from your app's `default_url_options` (Action Mailer's, then the router's). Mollie
must be able to reach it over the internet, so in development set a tunnel URL:

```ruby
# config/environments/development.rb
Pay::Mollie.webhook_host = "https://your-tunnel.trycloudflare.com"
```

## Using Mollie

```ruby
user.set_payment_processor(:mollie)
user.payment_processor.api_record # creates (or fetches) the Mollie customer
```

When the owner's email changes, Pay's `CustomerSyncJob` updates the Mollie customer.

Payment methods are Mollie mandates, created by a paid first payment through Mollie's hosted
checkout; `add_payment_method` and `update_payment_method` raise `Pay::NotSupportedError`.

### Charges, receipts and refunds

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

`refund!` refuses to refund more than `amount - amount_refunded`, asks Mollie for the refund,
syncs the charge from Mollie and sends Pay's refund email (`Pay.emails.refund`). It returns the
Mollie refund. Mollie finishes refunds later, so `amount_refunded` follows Mollie: the payment's
webhooks sync it again as the refund and any chargebacks progress. `capture` and `authorize` raise
`Pay::NotSupportedError`.

### Payment methods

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

## How pay-mollie plugs into Pay

Pay has no plugin API for processors. pay-mollie is a Rails engine that:

- autoloads `Pay::Mollie::Customer`, `Charge`, `Subscription` and `PaymentMethod`, which Pay finds
  by name (`set_payment_processor(:mollie)` → `Pay::Mollie::Customer`);
- appends its webhook route to `Pay::Engine.routes` (`routes.append`), so the route is drawn with
  Pay's own routes, wherever Pay is mounted;
- adds `mollie` scopes and `mollie?` to `Pay::Customer`, `Pay::Charge` and `Pay::Subscription`
  through Pay's load hooks;
- configures mollie-api-ruby (`to_prepare`) and subscribes its webhook handlers (`after_initialize`)
  only when `:mollie` is in `Pay.enabled_processors`. These run after your initializers, so
  enabling Mollie in `config/initializers/pay.rb` is enough.

All errors from Mollie are raised as `Pay::Mollie::Error` (a `Pay::Error`), with the original
mollie-api-ruby error as `cause`.

## Development

```sh
bundle install
bin/rails db:schema:load RAILS_ENV=test   # once
bundle exec rake                          # standard + tests
RAILS_VERSION=7.2 bundle exec rake test   # another Rails version
```

Tests use WebMock and VCR cassettes recorded against Mollie test mode. Tests whose cassette is
missing are skipped. To record one, put a **test** key in `mise.local.toml` (git-ignored) or the
environment and run the test:

```sh
MOLLIE_API_KEY=test_… bin/rails test test/models/pay/mollie/customer_test.rb
```

Cassettes never contain the key: it is filtered out, and recording with a `live_` key is refused.

## License

MIT
