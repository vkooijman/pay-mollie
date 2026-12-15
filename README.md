# pay-mollie

[![CI](https://github.com/vkooijman/pay-mollie/actions/workflows/ci.yml/badge.svg)](https://github.com/vkooijman/pay-mollie/actions/workflows/ci.yml)
[![Gem Version](https://badge.fury.io/rb/pay-mollie.svg)](https://rubygems.org/gems/pay-mollie)

[Mollie](https://www.mollie.com) as a payment processor for [Pay](https://github.com/pay-rails/pay):
subscriptions paid by card through Mollie's hosted checkout, kept in sync by webhooks.

pay-mollie uses Mollie's official Ruby client,
[mollie-api-ruby](https://github.com/mollie/mollie-api-ruby), for every call to Mollie. Pay's usual
calls (`checkout`, `subscribe`, `cancel`, `resume`, `swap`, `refund!`, …) work. Where Mollie can't
do what Pay expects, pay-mollie emulates it or raises `Pay::NotSupportedError`.

## Features

| Pay API | With Mollie |
| --- | --- |
| `checkout(mode: :subscription)` | Card first payment for the first period in Mollie's hosted checkout. Once it's paid, the Mollie subscription starts one interval later. |
| `checkout(mode: :setup)` | €0.00 card checkout that adds or replaces the card. Active subscriptions move to it. |
| `subscribe` | For customers that already have a valid mandate |
| `cancel`, `cancel_now!`, `resume` | Access lasts until the end of the paid period. `resume` creates a new Mollie subscription from that date. |
| `swap`, `change_quantity` | Take effect from the next payment, without proration |
| Payment methods | Mollie card mandates: brand, last 4 digits, expiry. `make_default!` moves subscriptions to the mandate; `detach` revokes it. |
| Charges | Paid payments, with refunds (`refund!`, also partial) and chargebacks. Pay's receipt and refund emails are sent. |
| Failed renewals | `past_due` and Pay's payment-failed email. The subscription is `canceled` once Mollie gives up. |
| Webhooks | Token in the URL, handled in the background. Fires `mollie.payment.*` events. |
| `charge`, `checkout(mode: :payment)` | Not supported yet (one-off payments) |
| `pause`, `unpause`, trials, proration, metered billing, billing portal | Not supported |

pay-mollie was developed and tested with EUR. Amounts are converted with Pay's currency table,
so other currencies aren't blocked.

## Requirements

- Pay 13 (`>= 13.0, < 14`)
- mollie-api-ruby 4.19 or later 4.x
- Rails 8.1 or later, Ruby 3.3 or later
- An Active Job backend (webhooks are handled in the background)
- A Mollie account with **Cards** enabled. Test mode is enough to try it.

## Installation

```ruby
# Gemfile
gem "pay", "~> 13.0"
gem "pay-mollie", "0.1.0.alpha2"   # a pre-release: name the version until 0.1.0 is out
```

Then install Pay as described in
[its docs](https://github.com/pay-rails/pay/blob/main/docs/1_installation.md):

```sh
bundle install
bin/rails pay:install:migrations
bin/rails db:migrate
```

```ruby
# app/models/user.rb
class User < ApplicationRecord
  pay_customer default_payment_processor: :mollie
end
```

## Configuration

### Credentials

| Setting | Environment variable | Credentials |
| --- | --- | --- |
| API key (`test_…` or `live_…`, from Mollie's dashboard → Developers → API keys) | `MOLLIE_API_KEY` | `mollie.api_key` |
| Webhook token (a long random secret you choose) | `MOLLIE_WEBHOOK_TOKEN` | `mollie.webhook_token` |

As with Pay's other processors, credentials can also be scoped per environment
(`production.mollie.api_key`). Generate a webhook token with `bin/rails secret`.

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
with the `processor_plan` stored on subscriptions. Quantities multiply the amount.

### Webhook URL

pay-mollie adds `POST /pay/webhooks/mollie` to Pay's routes and gives that URL, including the
token, to every payment and subscription it creates. There is nothing to set up in the Mollie
dashboard.

The host comes from your app's `default_url_options` (Action Mailer's, then the router's). Mollie
must be able to reach it over the internet:

- **Production:** your app's HTTPS URL. Mollie doesn't follow redirects for webhooks, so the host
  and scheme must not redirect.
- **Development:** a tunnel, such as `cloudflared tunnel --url http://localhost:3000` or
  `ngrok http 3000`:

  ```ruby
  # config/environments/development.rb
  config.hosts << ".trycloudflare.com"
  Pay::Mollie.webhook_host = "https://your-tunnel.trycloudflare.com"
  ```

See [docs/webhooks.md](docs/webhooks.md) for the details.

## Quick start

### 1. Send the customer to Mollie's checkout

New customers have no mandate yet, so their subscription starts with a checkout. They pay the
first period by card, which also creates the card mandate for the renewals.

```ruby
# config/routes.rb
resource :checkout, only: :create
get "checkout/return", to: "checkout_returns#show", as: :checkout_return

# app/controllers/checkouts_controller.rb
class CheckoutsController < ApplicationController
  def create
    checkout = current_user.payment_processor.checkout(
      mode: :subscription,
      plan: params.require(:plan),     # passed to your plan_resolver
      quantity: 1,
      redirect_url: checkout_return_url,
      cancel_url: checkout_return_url
    )
    redirect_to checkout.url, allow_other_host: true, status: :see_other
  end
end
```

With a test API key, Mollie's checkout lets you pick the outcome of the payment (paid, failed,
open, expired) instead of entering a real card.

### 2. Handle the customer's return

Mollie sends the customer back to `redirect_url`, and pay-mollie adds `mollie_payment_id=tr_…` to
it. `Pay.sync(params)` creates the subscription if the webhook hasn't done so already:

```ruby
# app/controllers/checkout_returns_controller.rb
class CheckoutReturnsController < ApplicationController
  def show
    case (result = Pay.sync(params))
    when Pay::Subscription
      redirect_to root_path, notice: "You're subscribed"
    when ::Mollie::Payment # not paid (yet)
      if result.open? || result.pending?
        redirect_to root_path, notice: "We're processing your payment"
      else
        redirect_to root_path, alert: "Your payment was #{result.status}"
      end
    else
      redirect_to root_path
    end
  end
end
```

The payment id in the URL can be tampered with. pay-mollie only ever attaches a payment to the
payment's own Pay customer, but check that the result belongs to `current_user` before you show
its details. See [docs/subscriptions.md](docs/subscriptions.md#the-return-page).

### 3. Manage the subscription

```ruby
subscription = current_user.payment_processor.subscription

subscription.cancel                # access until the end of the paid period
subscription.resume                # during that grace period
subscription.cancel_now!           # end it now (no refund)
subscription.swap("basic_yearly")  # new plan from the next payment
subscription.change_quantity(5)    # new quantity from the next payment

current_user.payment_processor.charges.last.refund!  # refund (part of) a payment
```

To update the card, send the customer to `checkout(mode: :setup)`: see
[docs/payment-methods.md](docs/payment-methods.md#updating-a-customers-card).

### 4. Schedule the reconciliation job

Mollie sends webhooks for payments, never for changes to a subscription itself. A subscription
Mollie canceled after failed retries, or one canceled in Mollie's dashboard, is only picked up by
syncing. Run `Pay::Mollie::SyncSubscriptionsJob` daily:

```yaml
# config/recurring.yml (Solid Queue)
production:
  sync_mollie_subscriptions:
    class: Pay::Mollie::SyncSubscriptionsJob
    schedule: every day at 4am
```

## Limitations and how they're emulated

Mollie can create, update and cancel a subscription, but a cancel is immediate and final, and
there is no pause, resume or proration.

- **Cancel:** `cancel` cancels the Mollie subscription straight away, so Mollie charges nothing
  more, and sets `ends_at` to the end of the paid-through day. The subscription stays active
  until then (`on_grace_period?`). A subscription canceled in Mollie's dashboard gets the same
  grace period once it's synced.
- **Resume:** Mollie can't undo a cancel, so `resume` creates a new Mollie subscription that starts
  on the old paid-through date. The customer isn't charged twice, and there is no gap.
- **No proration:** `swap` and `change_quantity` change the amount from the next payment. The
  `prorate:` option is ignored, and `cancel_now!` doesn't refund the rest of the period.
- **No pause:** `pause` and `unpause` raise `Pay::NotSupportedError`.
- **No trials yet:** the first period is paid at checkout.
- **Failed renewals:** Mollie retries a failed renewal itself (up to 5 times, about daily) and
  then cancels the subscription without a webhook. pay-mollie marks the subscription `past_due` on
  the first failure and finds the cancellation through the reconciliation job.
  `retry_failed_payment` and `pay_open_invoices` raise `Pay::NotSupportedError`.
- **Cards only:** checkouts offer card payments. Other recurring methods (SEPA Direct Debit,
  PayPal) aren't supported yet.
- **One Mollie account:** one API key per app. Mollie Connect (`Pay::Merchant`) isn't supported.

## Webhooks

Mollie's classic webhooks aren't signed: Mollie POSTs only `id=tr_…`, and you have to fetch the
payment from its API. pay-mollie relies on two things:

1. **A secret token in the URL.** Requests without the right token are rejected with 400.
2. **Fetching from Mollie.** The request only stores the id and enqueues Pay's
   `Pay::Webhooks::ProcessJob`. The job fetches the payment from Mollie and trusts only what
   Mollie returns, so a forged id can at most make pay-mollie read a payment again.

The job syncs the charge, subscription and payment method the payment belongs to, then fires
events you can subscribe to with Pay's webhook API:

| Event | Payload | When |
| --- | --- | --- |
| `mollie.payment.open`, `.pending`, `.paid`, `.failed`, `.expired`, `.canceled` | `::Mollie::Payment` | Every notification, for the payment's current status |
| `mollie.payment.refunded` | `::Mollie::Payment` | The refunded amount changed |
| `mollie.payment.charged_back` | `::Mollie::Payment` | The charged-back amount changed |
| `mollie.subscription.past_due` | `Pay::Subscription` | A renewal payment failed |

```ruby
# config/initializers/pay.rb
Pay::Webhooks.configure do |events|
  events.subscribe "mollie.payment.paid", ->(payment) { Rails.logger.info "Paid: #{payment.id}" }
end
```

Mollie may call a webhook more than once, so a subscriber can run twice for the same payment:
make it safe to repeat. See [docs/webhooks.md](docs/webhooks.md).

## Testing your app

- **Most tests don't need Mollie.** Pay's fake processor stands in for any processor:
  `user.set_payment_processor(:fake_processor, allow_fake: true)`.
- **Set dummy credentials** before your app boots, so pay-mollie is configured without a real key:

  ```ruby
  # test/test_helper.rb, before require_relative "../config/environment"
  ENV["MOLLIE_API_KEY"] ||= "test_dummy_api_key_for_tests_only"
  ENV["MOLLIE_WEBHOOK_TOKEN"] ||= "test_webhook_token"
  ```

- **Stub Mollie's API** with [WebMock](https://github.com/bblimke/webmock). Every call goes to
  `https://api.mollie.com/v2/…`. Use the response examples in
  [Mollie's API reference](https://docs.mollie.com/reference) as fixtures, and record real
  test-mode responses with VCR if you need more (filter the `Authorization` header).
- **Simulate a webhook** by posting to the route and running the enqueued job:

  ```ruby
  class MollieWebhookTest < ActionDispatch::IntegrationTest
    include ActiveJob::TestHelper

    test "a paid payment" do
      stub_request(:get, "https://api.mollie.com/v2/payments/tr_test?embed=refunds%2Cchargebacks")
        .to_return(body: file_fixture("mollie_payment.json").read, headers: {"Content-Type" => "application/hal+json"})

      post "/pay/webhooks/mollie", params: {id: "tr_test", token: ENV["MOLLIE_WEBHOOK_TOKEN"]}
      perform_enqueued_jobs
      # assert on Pay::Charge, Pay::Subscription or your own subscribers
    end
  end
  ```

- **Test your event subscribers directly** with
  `Pay::Webhooks.instrument(type: "mollie.payment.paid", event: ::Mollie::Payment.new(...))`.
- **Try the whole flow by hand** against Mollie test mode: Mollie's test checkout lets you pick
  each payment's outcome. Mollie can't call `localhost`, so you need a tunnel for webhooks.

## Documentation

- [Subscriptions](docs/subscriptions.md): checkout, the return page, statuses, cancel and resume,
  swap, failed renewals, the reconciliation job
- [Customers and payment methods](docs/payment-methods.md): mandates, the default card, updating
  a card
- [Charges, receipts and refunds](docs/charges.md)
- [Webhooks](docs/webhooks.md): the URL, the security model, named events
- [Development](docs/development.md): running the tests, how pay-mollie plugs into Pay, trying
  it against Mollie test mode
- [API docs](https://rubydoc.info/gems/pay-mollie) (YARD)
- [Changelog](CHANGELOG.md)

All errors from Mollie are raised as `Pay::Mollie::Error` (a `Pay::Error`), with the original
mollie-api-ruby error as `cause`.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md). Everyone taking
part is expected to follow the [code of conduct](CODE_OF_CONDUCT.md).

## License

[MIT](LICENSE)
