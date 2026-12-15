# Development

See also [CONTRIBUTING.md](../CONTRIBUTING.md).

## Running the tests

```sh
bundle install
bin/rails db:schema:load RAILS_ENV=test   # once
bundle exec rake                          # standard + tests
RAILS_VERSION=8.1 bundle exec rake test   # a specific Rails version
```

Tests use WebMock and VCR cassettes recorded against Mollie test mode. Tests whose cassette is
missing are skipped. To record one, put a **test** key in `mise.local.toml` (git-ignored) or the
environment and run the test:

```sh
MOLLIE_API_KEY=test_… bin/rails test test/models/pay/mollie/customer_test.rb
```

Cassettes never contain the key: it is filtered out, and recording with a `live_` key is refused.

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

## Trying pay-mollie against Mollie test mode

The dummy app in `test/dummy` doubles as a demo: a few plain pages that drive every part of
pay-mollie through Mollie's **test mode**. Use it to check changes by hand, and to repeat the
end-to-end scenarios below.

### Setup

1. A Mollie **test** API key (`test_…`, Mollie dashboard → Developers → API keys) in
   `mise.local.toml`, which git ignores:

   ```toml
   [env]
   MOLLIE_API_KEY = "test_…"
   ```

   The demo refuses `live_` keys.
2. In the Mollie dashboard (test mode), enable **Cards**. The demo only needs cards. Recording the
   subscription lifecycle cassettes (`test/models/pay/mollie/subscription_lifecycle_recorded_test.rb`)
   also needs **SEPA Direct Debit**: those tests create direct debit mandates through the API,
   because card mandates only come from a checkout.
3. Mollie can't call `localhost`, so webhooks go through a tunnel. Install cloudflared; its quick
   tunnels need no account:

   ```sh
   brew install cloudflared
   ```
4. Create the development database once:

   ```sh
   cd test/dummy && bin/rails db:prepare
   ```

### Running

```sh
mise exec -- test/dummy/bin/dev      # or test/dummy/bin/dev when mise is active in your shell
```

`bin/dev` starts a cloudflared quick tunnel to port 3000, then the Rails server with
`Pay::Mollie.webhook_host` set to the tunnel's `https://….trycloudflare.com` address. Ctrl-C
stops both. Open <http://localhost:3000>: you browse locally, only Mollie uses the tunnel.

- `PORT=3001 test/dummy/bin/dev` for another port.
- `MOLLIE_WEBHOOK_HOST=https://you.ngrok.app test/dummy/bin/dev` to use your own tunnel (ngrok, a
  named cloudflared tunnel) instead of starting one.

The webhook token is generated once and kept in `test/dummy/tmp/mollie_webhook_token`.

#### Pages

| Page | What it does |
| --- | --- |
| Sign in | Pick or create a user; no passwords. Each user is one Mollie customer. |
| Plans | Subscribe to a plan (with a quantity) through Mollie's hosted checkout. `daily` and `daily_plus` renew every day. |
| Return page | Where Mollie sends the customer back; shows what `Pay.sync(params)` returned. |
| Billing | Subscriptions (cancel, cancel now, resume, swap, change quantity, sync), payment methods (make default, update card), charges (full or partial refund), the reconciliation job. |
| Activity | The `mollie.*` events webhooks fired, the emails Pay sent (kept in memory, not delivered), and a form that handles a payment id as its webhook would. |

#### Good to know

- **The tunnel address changes on every `bin/dev` run.** Mollie keeps the webhook URL a payment
  or subscription was created with, so notifications for objects from an earlier run go to an
  address that no longer exists. Handle such a payment on the Activity page, or press Sync on
  the Billing page. For renewal tests that span days, keep `bin/dev` running (and the Mac awake),
  or use a named tunnel with a fixed address. A quick tunnel can also stop on its own (on
  2026-12-14 one answered "Tunnel not found" after about three and a half hours). After a
  restart, point a subscription's renewals at the new address by updating its `webhookUrl` in
  Mollie (`Mollie::Customer::Subscription.update(id, customer_id:, webhook_url:)`), keeping the
  path and token.
- A fresh quick tunnel can take a few seconds to answer. Mollie retries failed webhooks.
- Emails use the `:test` delivery method: nothing leaves the machine; the Activity page shows them.

### End-to-end scenarios

Run these after changes to checkout, sync or webhooks, and before a release. Mollie's test
checkout lets you choose each payment's outcome. Record the run in the results table below.

1. **New subscription, paid.** Subscribe to `daily`, pay. The return page shows the subscription;
   Billing shows it `active`, the first payment as a charge linked to it, and the card as the
   default payment method; Activity shows `mollie.payment.paid` and a receipt email.
2. **First payment failed, open or expired.** Subscribe and choose each outcome in turn. No
   subscription and no charge are created. The return page shows `failed` and `open`; after
   `expired` Mollie doesn't send the customer back (by design), only the webhook arrives. Mollie
   sends no webhook for `open`. The card test checkout has no `canceled` outcome: a customer
   cancels by leaving through the checkout's back link, which goes to the cancel URL (also the
   return page). Mollie creates a mandate even for these payments: `invalid` ones are ignored, a
   `pending` one (from an open payment) can show up as a payment method but never becomes the
   default, and is removed once the payment expires.
3. **Renewal paid.** The day after scenario 1, Mollie charges the renewal. Billing shows a second
   charge linked to the subscription, and the period moved one day forward.
4. **Renewal failed, then paid.** A failed renewal makes the subscription `past_due` and sends a
   payment-failed email; Mollie's paid retry makes it `active` again. Test mode can't produce a
   failed card renewal: Mollie creates the renewal already `paid` (seen on 2026-12-15, paid within
   a second), and the `changePaymentState` page of a paid payment only offers a refund or a
   chargeback. So simulate it in `test/dummy` with `bin/rails runner`: copy a real renewal payment
   (`Mollie::Payment.new(payment.attributes.merge(...))`, snake_case keys) into a failed one with
   a new id and no `paid_at`, then a paid one created after it, and pass each to
   `Pay::Mollie::Webhooks::Notification#call` with `fetch_payment` replaced by one that returns
   the copy. The subscription sync still talks to Mollie. Back up the database first and restore
   it afterwards, because the paid copy leaves a charge that Mollie doesn't know.
5. **Cancel and resume.** Cancel: the subscription stays active until the end of the paid-through
   day (grace period) and its Mollie subscription is canceled. Resume within the grace period:
   a new Mollie subscription whose first payment is on the old end date, so nothing is charged
   twice.
6. **Cancel now, swap, change quantity.** Cancel now ends it at once. Swap `daily` → `daily_plus`
   and `daily` → `basic_monthly` (an interval change), and change the quantity: the Mollie
   subscription's amount and interval change from the next payment, and `nextPaymentDate` is
   kept. (Mollie itself keeps `nextPaymentDate` when the interval is PATCHed, checked on
   2026-12-14; pay-mollie PATCHes it back should that ever change.) The current period keeps
   its start: a daily period swapped to monthly still shows today → tomorrow.
7. **Update card.** Billing → Update card, pay the €0.00 setup checkout with another card. The new
   mandate becomes the default and the subscriptions are moved to it. Mollie can report the
   payment paid a moment before the new mandate is `valid` (seen on 2026-12-14: still `pending`
   when the customer returned, valid within a second); pay-mollie waits for it, and finishes in
   `Pay::Mollie::CompleteSetupCheckoutJob` if it takes longer.
8. **Refunds.** Refund part of a charge (`0,40`), then the rest (amount left empty). Refunding the
   rest asks Mollie for its `amountRemaining`, which leaves out the first refund even while it is
   still pending. "Refunded" (`amount_refunded`) counts each refund right away, as Stripe does,
   although Mollie only counts it in `amountRefunded` once processed: in test mode a new refund
   stayed `pending` for at least several minutes (seen on 2026-12-14). A refund made in the
   Mollie dashboard shows up with its webhook, which also fires `mollie.payment.refunded`.
9. **Webhook security.** A wrong token is refused:

   ```sh
   curl -i -d id=tr_x "https://<tunnel>/pay/webhooks/mollie?token=wrong"   # 400
   ```

   Replaying a notification changes nothing: handle an already processed payment on the Activity
   page twice; no new charge and no second email.
10. **Canceled outside the app.** Cancel a subscription in the Mollie dashboard, or with
    `Mollie::Customer::Subscription.delete` (as on 2026-12-14). Mollie sends no webhook for that.
    Billing → Run reconciliation job: the subscription keeps access until the end of its paid-through
    day (grace period, like Cancel) and is canceled after that.

#### Results

| Date | Gem version | Scenarios | Result | Notes |
| --- | --- | --- | --- | --- |
| 2026-12-14 | 0.1.0.pre | 1, 2, 5–10 | Passed | Fixed along the way: the period start after an interval swap, a card update whose mandate was still pending, local subscriptions keeping the old mandate, refunding the rest while a refund is pending. A subscription canceled outside the app now keeps access until its paid-through day. |
| 2026-12-15 | 0.1.0.pre | 3, 4 | Passed | 3: Mollie charged the renewal at 01:29; its webhook was missed because the quick tunnel had stopped, so it was sent again by hand through a new tunnel: second charge, period moved one day, receipt email. 4: simulated (see the scenario): `past_due` with the failure reason, one payment-failed email (none on a repeated webhook), `mollie.subscription.past_due` fired, then `active` again after the paid retry. Mollie's own retry of a failed renewal can't be tested in test mode. |

Record what Mollie did that wasn't obvious (for example how changing the interval affected
`nextPaymentDate`, or that a test-mode card renewal can't be made to fail).
