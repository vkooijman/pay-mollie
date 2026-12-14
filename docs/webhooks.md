# Webhooks

Mollie calls a webhook URL whenever a payment changes. pay-mollie gives every payment and
subscription it creates that URL, stores each notification and handles it in the background.

## Webhook URL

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

## Security model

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

## What happens for a notification

In the background job, for the fetched payment, pay-mollie:

- syncs the Pay charge (only paid payments become charges);
- finishes a hosted checkout when a paid first payment carries `pay_checkout` metadata;
- syncs the Pay subscription when the payment belongs to a Mollie subscription (Mollie sends no
  webhooks for changes to subscriptions themselves);
- marks the subscription `past_due` when a recurring subscription payment failed, and `active`
  again when a later one is paid (see [Failed renewals](subscriptions.md#failed-renewals));
- syncs the payment method (mandate) of a first payment.

## Named events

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
