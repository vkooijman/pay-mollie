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
- marks the subscription `past_due` when a recurring subscription payment failed, and `active`
  again when a later one is paid (see [Failed renewals](#failed-renewals));
- syncs the payment method (mandate) of a first payment.

### Named events

Then it fires events you can subscribe to with Pay's webhook API. The payload is the
`::Mollie::Payment` (mollie-api-ruby), with its refunds and chargebacks embedded:

| Event | When |
| --- | --- |
| `mollie.payment.open`, `.pending`, `.paid`, `.failed`, `.expired`, `.canceled` | On every notification, for the payment's current status |
| `mollie.payment.refunded` | The refunded amount (refunds that haven't failed or been canceled) differs from the Pay charge's `amount_refunded` (or the payment has a refund and no Pay charge yet). A refund made with `refund!` is already counted, so its webhooks don't fire it again. |
| `mollie.payment.charged_back` | The charged-back amount differs from the Pay charge's (or the payment has a chargeback and no Pay charge yet) |
| `mollie.subscription.past_due` | A renewal payment failed. Fired once per failed payment, with the **Pay subscription** as payload (synced; it may already be `canceled` when Mollie gave up) |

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

### Updating a customer's card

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
  becomes active again (see failed renewals).
- An abandoned or failed checkout changes nothing: the old card stays the default.

### Subscriptions

A Mollie subscription can only be created for a customer with a valid mandate. For a customer
that already has one, `subscribe` creates it directly; new customers start with a checkout.

```ruby
pay_customer = user.payment_processor
pay_customer.subscribe(plan: "basic_monthly", quantity: 3)                         # first charge today
pay_customer.subscribe(plan: "basic_monthly", start_date: Date.current + 1.month) # first charge later
```

`subscribe` charges the default payment method's mandate (otherwise the customer's first valid
mandate at Mollie) and raises `Pay::Mollie::Error` when there is none. The Mollie subscription
gets the plan's amount × quantity and interval, a description that is unique among the
customer's active subscriptions (`"Basic (monthly) (default)"`), the webhook URL, and metadata
(`pay_name`, `pay_plan`, `pay_quantity`, `pay_subscription_id`) that links it and its payments
back to the Pay subscription.

Mollie sends no webhook when a subscription itself changes, so pay-mollie syncs subscriptions
on each of their payments (and in a reconciliation job). To sync by hand:

```ruby
pay_customer.sync_subscriptions  # every Mollie subscription of the customer
subscription.sync!               # one subscription
```

How Mollie's statuses show up in Pay:

| Mollie | Pay `status` | Notes |
| --- | --- | --- |
| `pending` (waiting for a mandate) | `incomplete` | |
| `active` | `active` | stays `past_due` while a failed renewal payment is unresolved |
| `suspended` (mandate became invalid) | `past_due` | |
| `canceled` / `completed`, canceled through Pay | `active` until `ends_at`, then `canceled` | access until the paid-through date: `on_grace_period?` is true |
| `canceled` / `completed`, canceled outside the app (Mollie dashboard, API) while `active` and paid | `active` until the end of the paid-through day, then `canceled` | `ends_at` = the end of the day of `current_period_end`, as with `cancel`: Mollie stops future payments, the paid period still counts |
| `canceled` / `completed`, canceled by Mollie (or after the paid period) | `canceled` | `ends_at` = when Mollie canceled it; Mollie cancels a subscription after its failed retries |

The current period ends on Mollie's next payment date and starts one interval before it.
Mollie subscriptions can't be paused: `pause` and `unpause` raise `Pay::NotSupportedError`.

### Subscription lifecycle

Mollie can only create, update and cancel a subscription. A cancel is immediate and can't be
undone, and there is no pause, resume or proration. pay-mollie emulates Pay's lifecycle on top of
that, so Pay's usual calls work:

```ruby
subscription.cancel                    # cancel at the end of the paid period
subscription.cancel_now!               # end it now
subscription.resume                    # during the grace period
subscription.swap("basic_yearly")      # new plan from the next payment
subscription.change_quantity(5)        # new quantity from the next payment
```

- **`cancel`** reads the paid-through date (Mollie's next payment date, otherwise
  `current_period_end`) and cancels the Mollie subscription straight away, so Mollie makes no
  more payments. Locally `ends_at` becomes the end of the paid-through day (in `Time.zone`) and
  `status` is left alone, so `active?`, `subscribed?` and `on_grace_period?` stay true until then.
  `ends_at` is saved before Mollie is called and rolled back if Mollie refuses. A `past_due`
  subscription is canceled immediately (as Pay does for Stripe) unless you pass
  `past_due_cancel_now: false`; an `incomplete` one, or one without a paid-through date in the
  future, is canceled immediately too.
- **`cancel_now!`** cancels at Mollie and sets `status: "canceled"`, `ends_at: Time.current`.
  There is **no refund or proration**: the rest of the paid period is not credited. Pay calls it
  when an active subscription is destroyed.
  A subscription Mollie no longer has, or has canceled already (Mollie answers a second cancel
  with an error), counts as canceled, so it doesn't raise.
- **`resume`** works only during the grace period (`resumable?` is `on_grace_period?`); otherwise
  it raises `Pay::Mollie::Error`. Mollie can't undo a cancel, so pay-mollie creates a **new**
  Mollie subscription for the plan and quantity that **starts on the old paid-through date**: no
  double charge and no gap. It uses the default payment method's mandate (otherwise the old
  subscription's), a unique description and the same metadata, including `pay_subscription_id`.
  The same Pay subscription moves to it: `processor_id` becomes the new `sub_…` and the old id is
  kept in `data["mollie_previous_subscription_ids"]`. Payments of the new Mollie subscription
  link to the same Pay subscription; syncing the old, canceled one changes nothing.
- **`swap(plan)`** PATCHes the Mollie subscription's amount (plan amount × quantity), interval,
  description and metadata (Mollie replaces metadata on update, so pay-mollie sends every key).
  **No proration**: the new amount is charged from the next payment, and `prorate:` /
  `proration_behavior:` are ignored. When the interval changes (monthly to yearly), the next
  payment stays on the date the customer has paid up to: if Mollie moves it, pay-mollie PATCHes
  `startDate` back to it. During the grace period `swap` resumes the subscription first, so a plan
  change brings it back (as with Stripe). A subscription that has ended can't be swapped: Mollie
  refuses updates to canceled subscriptions, so pay-mollie raises `Pay::Mollie::Error`.
- **`change_quantity(quantity)`** PATCHes the amount (plan amount × quantity) and
  `metadata.pay_quantity`, from the next payment, without proration. `quantity` must be at least 1.
  During the grace period only the local quantity changes; `resume` uses it.
- **Not supported:** `pause` and `unpause`; `retry_failed_payment` and `pay_open_invoices` raise
  `Pay::NotSupportedError`: Mollie retries failed renewals itself and has no invoices.

Every method accepts and ignores options it doesn't know (Jumpstart Pro calls
`cancel_now!(invoice_now: true)`).

### Failed renewals

When a renewal payment fails, Mollie keeps the subscription `active` and retries the charge up to
5 times, about once a day; each retry is a new payment. When the retries run out (or straight away
for some failures, such as an inactive payment method) Mollie **cancels the subscription without
telling you**. pay-mollie handles it like this:

1. **A failed renewal** (a `failed` payment with sequence type `recurring` of a subscription) sets
   the Pay subscription to `past_due` and stores the payment in `data["mollie_failed_payment_id"]`,
   with `data["mollie_failure_reason"]` (Mollie's `details.failureReason`, such as
   `"insufficient_funds"`). It sends Pay's `payment_failed` email (`Pay.emails.payment_failed`)
   once per failed payment, however often Mollie delivers the webhook, fires
   `mollie.subscription.past_due`, and syncs the subscription: if Mollie already canceled it, it
   ends up `canceled`.
2. **A later paid payment** of the subscription (a successful retry, or the next renewal after the
   customer added a new card) clears the failure and sets the subscription `active` again.
3. **Mollie gave up** and canceled the subscription: the next sync (the reconciliation job below)
   sets it `canceled`, with `ends_at` = when Mollie canceled it.

Webhooks can arrive late and out of order, so payments are ordered by Mollie's `createdAt`: a paid
payment only clears a failure created before it, and a failed payment is ignored once a paid
renewal created after it has been seen.

The payment-failed email gets `pay_customer`, `pay_subscription`, `mollie_payment_id` and
`mollie_failure_reason` as mailer params. Pay's default template needs only `pay_customer` and
links to `root_url`; point customers to your own billing page by overriding
`app/views/pay/user_mailer/payment_failed.html.erb`. A customer updates their card with
`checkout(mode: :setup)`.

### Reconciliation job

Mollie sends webhooks only for payments, never for changes to a subscription itself, so a
subscription Mollie canceled after failed retries, or one canceled or changed in the Mollie
dashboard, would otherwise only show up in Pay at its next payment, or never. (A subscription
canceled in the dashboard keeps access until the end of its paid period, like `cancel`.)
`Pay::Mollie::SyncSubscriptionsJob` syncs every Mollie subscription that isn't ended (`active`,
`trialing`, `past_due`, `incomplete`, or on its grace period). It waits
`Pay::Mollie::SyncSubscriptionsJob.sync_delay` seconds (default 0.2) between Mollie calls, and
logs and skips subscriptions that fail to sync. Run it daily:

```yaml
# config/recurring.yml (Solid Queue)
production:
  sync_mollie_subscriptions:
    class: Pay::Mollie::SyncSubscriptionsJob
    schedule: every day at 4am
```

```ruby
# config/initializers/sidekiq.rb (sidekiq-cron, with Active Job's Sidekiq adapter)
Sidekiq.configure_server do |config|
  config.on(:startup) do
    Sidekiq::Cron::Job.create(
      name: "Sync Mollie subscriptions",
      cron: "0 4 * * *",
      class: "Pay::Mollie::SyncSubscriptionsJob",
      active_job: true
    )
  end
end
```

To sync one customer's subscriptions, pass its Mollie customer id (the Pay customer's
`processor_id`):

```ruby
Pay::Mollie::SyncSubscriptionsJob.perform_later(customer_id: user.payment_processor.processor_id)
```

### Starting a subscription through checkout

New customers have no mandate yet, so their subscription starts with Mollie's hosted checkout.
The customer pays the first period by card; that **first payment** also creates the card mandate.

```ruby
checkout = current_user.payment_processor.checkout(
  mode: :subscription,
  plan: "basic_monthly",
  quantity: 3,                         # default 1; the payment is the plan's amount × quantity
  name: "default",                     # the Pay subscription name (default Pay.default_product_name)
  redirect_url: checkout_returns_url,  # default: the app's root URL
  cancel_url: pricing_url,             # optional
  locale: "nl_NL"                      # optional
)
redirect_to checkout.url, allow_other_host: true, status: :see_other
```

`checkout` returns a `Pay::Mollie::Checkout` (`id` is the payment id `tr_…`, `url` Mollie's
checkout page, `payment` the `::Mollie::Payment`). Mollie doesn't tell the app which payment a
returning customer paid, so pay-mollie adds `mollie_payment_id=tr_…` to `redirect_url` and
`cancel_url`.

Once the payment is paid, pay-mollie creates the Mollie subscription on the new mandate, with its
first renewal one interval after the day the first payment was paid, and records the first payment
as a charge on it. Both the payment's webhook and the customer's return can do this; whichever
comes first does it, and the other finds the subscription it created (a row lock on the Pay
customer and the subscription's `data["mollie_first_payment_id"]` make sure exactly one Mollie
subscription is created).

The Mollie subscription carries `metadata.pay_first_payment_id`. If Mollie created it but saving
the Pay subscription failed (the transaction rolled back), the next attempt adopts that Mollie
subscription instead of creating a second one, so the customer is never charged twice.

The row lock needs a database with row locks: PostgreSQL, MySQL, or SQLite on Rails 8 (which
starts transactions with `BEGIN IMMEDIATE`). On Rails 7.2 with SQLite, two completions at the same
moment can fail with `SQLite3::BusyException`; the webhook's retry then finishes the checkout.

The return page shows whatever `Pay.sync` returns for the payment id in the URL. pay-mollie never
attaches a payment to another customer's records, but check that the returned subscription or
payment belongs to `current_user` before showing its details, as you would with Pay's other
processors.

#### The return page

`Pay.sync(params)` understands `mollie_payment_id` (Pay's own `session_id`, `transaction_id`, …
keep working), so a return controller that calls it, such as Jumpstart Pro's
`Checkout::ReturnsController`, works unchanged. `Pay::Mollie.sync_from_params(params)` does the
same for Mollie only. It returns:

| Payment status | Returns |
| --- | --- |
| `paid` (subscription checkout) | the `Pay::Mollie::Subscription` |
| `paid` (card update checkout) | what that checkout returns |
| `open`, `pending` | the `::Mollie::Payment`: show "processing"; the webhook finishes it |
| `failed`, `canceled`, `expired` | the `::Mollie::Payment`, with that `status` |
| unknown id, or a customer that isn't a Pay customer | `nil` |

```ruby
case (result = Pay.sync(params))
when Pay::Subscription then redirect_to dashboard_path, notice: "You're subscribed"
when ::Mollie::Payment then redirect_to pricing_path, alert: "Payment #{result.status}"
end
```

The payment id in the URL can be tampered with. The return sync fetches the payment from Mollie
and only ever attaches data to the payment's own Pay customer, never to the signed-in user, so
someone else's id can't add a subscription to the wrong account. Check
`result.customer.owner` if your page shows details of what it returns.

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

To try everything by hand against Mollie test mode, the dummy app has demo pages and a
`test/dummy/bin/dev` script that starts them behind a cloudflared tunnel; see
[docs/development.md](docs/development.md).

## License

MIT
