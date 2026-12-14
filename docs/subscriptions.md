# Subscriptions

Mollie has no plans: every subscription carries its own amount and interval, which pay-mollie
gets from your `plan_resolver` (see [the README](../README.md#configuration)). A Mollie subscription can only be created for a
customer with a valid mandate, so new customers start with a checkout.

## Starting a subscription through checkout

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

The lock works on PostgreSQL and MySQL (row locks) and on SQLite (Rails starts SQLite
transactions with `BEGIN IMMEDIATE`, so writers wait for each other).

The return page shows whatever `Pay.sync` returns for the payment id in the URL. pay-mollie never
attaches a payment to another customer's records, but check that the returned subscription or
payment belongs to `current_user` before showing its details, as you would with Pay's other
processors.

### The return page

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

## Subscribing a customer that already has a mandate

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
on each of their payments (and in the [reconciliation job](#reconciliation-job)). To sync by hand:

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

## Subscription lifecycle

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

## Failed renewals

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

## Reconciliation job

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
