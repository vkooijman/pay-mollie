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
must reach it directly over the public internet, so:

- In production, use the HTTPS URL of your app. Mollie doesn't follow redirects for webhooks (a
  301/302 turns the POST into a GET without the id), so don't let the host or scheme redirect.
- In development, run a tunnel (for example `cloudflared tunnel --url http://localhost:3000` or
  `ngrok http 3000`) and point pay-mollie at it:

```ruby
# config/environments/development.rb
Pay::Mollie.webhook_host = "https://your-tunnel.trycloudflare.com"
```

Allow the tunnel's host in `config.hosts` too. The URL is stored on each Mollie payment and
subscription when it is created, so objects created through an old tunnel keep calling it.

## Webhooks

### Security model

Mollie's classic webhooks are not signed: Mollie POSTs only `id=tr_…` and expects you to fetch the
object from its API. pay-mollie relies on two things:

1. **The token in the URL.** Requests without the configured `token` (compared in constant time)
   are rejected with 400, as are all requests while no token is configured, and ids that don't look
   like Mollie ids. Rails filters `token` parameters from its logs by default
   (`filter_parameter_logging.rb`); keep it that way.
2. **Fetching from Mollie.** The request only stores the id (`Pay::Webhook`, processor `mollie`,
   event type `notification`) and enqueues Pay's `Pay::Webhooks::ProcessJob`; it never calls Mollie,
   so it answers well within Mollie's 15 second timeout. The job fetches the payment from Mollie
   (with its refunds and chargebacks) and trusts only what Mollie returns. A forged id can at most
   make pay-mollie re-read a payment.

Refund and chargeback ids (`re_…`, `chb_…`) are acknowledged with 200 and ignored: Mollie also
calls the payment's webhook for those. When Mollie no longer knows a payment (404), the job logs it
and succeeds. Other errors are raised, so your Active Job backend retries the job and the
`Pay::Webhook` row is kept until it succeeds. Mollie itself retries a webhook that doesn't get a 2xx
10 times over about 26 hours. Everything pay-mollie does for a notification is safe to repeat.

Next-gen signed webhooks (`X-Mollie-Signature`) are not supported yet: they don't cover
subscriptions, and mollie-api-ruby doesn't support them.

### What happens for a notification

In the background job, for the fetched payment, pay-mollie:

- syncs the Pay charge (only paid payments become charges);
- finishes a hosted checkout when a paid first payment carries `pay_checkout` metadata;
- syncs the Pay subscription when the payment belongs to a Mollie subscription (Mollie sends no
  webhooks for changes to subscriptions themselves);
- marks the subscription `past_due` when a recurring subscription payment failed;
- syncs the payment method (mandate) of a first payment.

### Named events

Then it fires events you can subscribe to with Pay's webhook API. The payload is the
`::Mollie::Payment` (mollie-api-ruby), with its refunds and chargebacks embedded:

| Event | When |
| --- | --- |
| `mollie.payment.open`, `.pending`, `.paid`, `.failed`, `.expired`, `.canceled` | On every notification, for the payment's current status |
| `mollie.payment.refunded` | The refunded amount differs from the Pay charge's `amount_refunded` (or the payment has a refund and no Pay charge yet) |
| `mollie.payment.charged_back` | The charged-back amount differs from the Pay charge's (or the payment has a chargeback and no Pay charge yet) |

```ruby
# config/initializers/pay.rb
Pay::Webhooks.configure do |events|
  events.subscribe "mollie.payment.paid", ->(payment) {
    Rails.logger.info "Mollie payment #{payment.id} paid: #{payment.amount.value} #{payment.amount.currency}"
  }
end
```

Mollie calls a payment's webhook again for each refund and chargeback, and may deliver a webhook
more than once, so a status event can fire several times for one payment (a refund of a paid
payment fires `mollie.payment.paid` again, with `mollie.payment.refunded`). Make subscribers safe
to run twice. Pay subscribes by prefix: `"mollie.payment"` receives every payment event, and
pay-mollie's own `mollie.notification` handler never receives them.

## Using Mollie

```ruby
user.set_payment_processor(:mollie)
user.payment_processor.api_record # creates (or fetches) the Mollie customer
```

When the owner's email changes, Pay's `CustomerSyncJob` updates the Mollie customer.

Payment methods are Mollie mandates, created by a paid first payment through Mollie's hosted
checkout; `add_payment_method` and `update_payment_method` raise `Pay::NotSupportedError`.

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
