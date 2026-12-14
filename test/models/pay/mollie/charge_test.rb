require "test_helper"

class Pay::Mollie::ChargeTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  MOLLIE_API = MollieTestHelpers::MOLLIE_API

  setup do
    @pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
  end

  # == sync

  test "sync creates a charge from a paid card payment" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)

    assert_instance_of Pay::Mollie::Charge, charge
    assert charge.persisted?
    assert_equal @pay_customer, charge.customer
    assert_equal "tr_7UhSN1zuXS", charge.processor_id
    assert_equal 19_99, charge.amount
    assert_equal "eur", charge.currency
    assert_equal 0, charge.amount_refunded
    assert_equal 0, charge.amount_charged_back
    assert_equal Time.utc(2026, 12, 12, 10, 1, 30), charge.created_at
    assert_equal "card", charge.payment_method_type
    assert_equal "Mastercard", charge.brand
    assert_equal "6787", charge.last4
    assert_equal({"pay_checkout" => "subscription", "pay_name" => "default", "pay_plan" => "basic_monthly", "pay_quantity" => 1}, charge.metadata)
    assert_equal "tr_7UhSN1zuXS", charge.object["id"]
    assert_equal "paid", charge.object["status"]
    assert_nil charge.subscription
  end

  test "sync fetches the payment when no object is given" do
    stub = stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment, query: PAYMENT_WITH_REFUNDS)

    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS")

    assert_requested stub
    assert_equal "tr_7UhSN1zuXS", charge.processor_id
  end

  test "sync returns nil and creates nothing for payments that aren't paid" do
    %w[open pending authorized failed expired canceled].each do |status|
      object = mollie_object(::Mollie::Payment, :payment_open, status: status)

      assert_nil Pay::Mollie::Charge.sync(object.id, object: object), status
    end

    assert_equal 0, Pay::Charge.count
  end

  test "sync returns nil for a fetched failed payment" do
    stub_mollie(:get, "payments/tr_7UhSN1zuXS", response: mollie_json(:payment_open, status: "failed"), query: PAYMENT_WITH_REFUNDS)

    assert_nil Pay::Mollie::Charge.sync("tr_7UhSN1zuXS")
    assert_equal 0, Pay::Charge.count
  end

  test "sync returns nil for a zero amount payment that only adds a card" do
    object = payment(amount: {value: "0.00", currency: "EUR"}, metadata: {pay_checkout: "setup"})

    assert_no_enqueued_emails do
      assert_nil Pay::Mollie::Charge.sync(object.id, object: object)
    end
    assert_equal 0, Pay::Charge.count
  end

  test "sync returns nil when the payment's customer is unknown" do
    assert_nil Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(customerId: "cst_unknown"))
    assert_nil Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(customerId: nil))
    assert_equal 0, Pay::Charge.count
  end

  test "sync twice leaves one charge and updates it" do
    first = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    second = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(details: {cardNumber: "1111"}))

    assert_equal first, second
    assert_equal 1, Pay::Charge.count
    assert_equal "1111", first.reload.last4
  end

  test "sync stores the refunded amount of a refunded payment" do
    Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)

    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(
      amountRefunded: {value: "5.00", currency: "EUR"}, amountRemaining: {value: "14.99", currency: "EUR"}
    ))

    assert_equal 5_00, charge.reload.amount_refunded
    assert charge.partial_refund?
  end

  test "sync stores the charged back amount" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(amountChargedBack: {value: "19.99", currency: "EUR"}))

    assert_equal 19_99, charge.reload.amount_charged_back
  end

  test "sync wraps Mollie errors" do
    stub_mollie_error(:get, "payments/tr_missing", status: 404, title: "Not Found", query: PAYMENT_WITH_REFUNDS)

    error = assert_raises(Pay::Mollie::Error) { Pay::Mollie::Charge.sync("tr_missing") }
    assert error.not_found?
  end

  test "sync links the charge to the subscription find_for_payment returns" do
    subscription = @pay_customer.subscriptions.create!(processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active")
    renewal = mollie_object(::Mollie::Payment, :payment_recurring)

    charge = with_find_for_payment(->(found) { subscription if found.equal?(renewal) }) do
      Pay::Mollie::Charge.sync(renewal.id, object: renewal)
    end

    assert_equal subscription, charge.reload.subscription
  end

  test "sync doesn't link another customer's subscription" do
    other_customer = create_mollie_customer(processor_id: "cst_other")
    subscription = other_customer.subscriptions.create!(processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active")
    renewal = mollie_object(::Mollie::Payment, :payment_recurring)

    charge = with_find_for_payment(->(_payment) { subscription }) do
      Pay::Mollie::Charge.sync(renewal.id, object: renewal)
    end

    assert_nil charge.subscription
  end

  test "sync links a subscription checkout's first payment to the subscription it created" do
    subscription = @pay_customer.subscriptions.create!(processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly",
      status: "active", data: {"mollie_first_payment_id" => "tr_7UhSN1zuXS"})

    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)

    assert_equal subscription, charge.subscription
  end

  test "sync again keeps the subscription a charge is linked to when it can't find one" do
    subscription = @pay_customer.subscriptions.create!(processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active")
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    charge.update!(subscription: subscription)

    Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(amountRefunded: {value: "19.99", currency: "EUR"}))

    assert_equal subscription, charge.reload.subscription
    assert_equal 19_99, charge.amount_refunded
  end

  test "sync stores other payment methods under Mollie's name" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(method: "paypal", details: nil))

    assert_equal "paypal", charge.payment_method_type
    assert_nil charge.brand
    assert_equal "PayPal", charge.charged_to
  end

  # == Receipts

  test "sync sends the receipt once when the charge is created" do
    assert_enqueued_emails 1 do
      Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    end
    charge = Pay::Mollie::Charge.last

    assert_enqueued_email_with Pay::UserMailer, :receipt, params: {pay_customer: @pay_customer, pay_charge: charge}
    assert charge.receipt_sent_at.present?
  end

  test "sync never sends the receipt again" do
    Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)

    assert_no_enqueued_emails do
      Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(amountRefunded: {value: "19.99", currency: "EUR"}))
      Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    end
  end

  test "sync doesn't send the receipt when receipt emails are off" do
    with_email_setting(:receipt, false) do
      assert_no_enqueued_emails do
        Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
      end
    end
  end

  # == Card details

  test "charged_to and amount_with_currency render a Mollie card charge in EUR" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)

    assert_equal "Mastercard (**** **** **** 6787)", charge.charged_to
    assert_equal "€19,99", charge.amount_with_currency # Pay's currency table formats EUR with a decimal comma
  end

  test "charged_to renders brands with spaces" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(details: {cardLabel: "American Express", cardNumber: "0005"}))

    assert_equal "American Express (**** **** **** 0005)", charge.charged_to
  end

  test "charged_to falls back to Card when Mollie gives no card label" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(details: {cardLabel: nil}))

    assert_equal "Card (**** **** **** 6787)", charge.charged_to
  end

  # == api_record

  test "api_record fetches the payment" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    stub = stub_mollie(:get, "payments/tr_7UhSN1zuXS", fixture: :payment, query: PAYMENT_WITH_REFUNDS)

    record = charge.api_record

    assert_instance_of ::Mollie::Payment, record
    assert_equal "tr_7UhSN1zuXS", record.id
    assert_requested stub
  end

  test "api_record wraps Mollie errors" do
    charge = @pay_customer.charges.create!(processor_id: "tr_gone", amount: 19_99, currency: "eur")
    stub_mollie_error(:get, "payments/tr_gone", status: 404, title: "Not Found", query: PAYMENT_WITH_REFUNDS)

    assert_raises(Pay::Mollie::Error) { charge.api_record }
  end

  # == refunded amount

  test "sync counts refunds from when they are created, as Stripe does, but not failed or canceled ones" do
    refunds = {"pending" => "5.00", "refunded" => "2.00", "queued" => "0.50", "processing" => "0.25", "failed" => "3.00", "canceled" => "1.00"}
      .map { |status, value| mollie_json(:refund, id: "re_#{status}", status: status, amount: {value: value, currency: "EUR"}) }

    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment_with_refunds(refunds, amountRefunded: {value: "2.00", currency: "EUR"}))

    assert_equal 7_75, charge.amount_refunded
    assert charge.partial_refund?
  end

  test "sync takes Mollie's amountRefunded when no refunds are embedded, or when it is more" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(amountRefunded: {value: "4.00", currency: "EUR"}))
    assert_equal 4_00, charge.amount_refunded

    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment_with_refunds([], amountRefunded: {value: "6.00", currency: "EUR"}))
    assert_equal 6_00, charge.amount_refunded
  end

  test "a failed refund stops counting at the next sync" do
    pending = [mollie_json(:refund, status: "pending", amount: {value: "5.00", currency: "EUR"})]
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment_with_refunds(pending))
    assert_equal 5_00, charge.amount_refunded

    failed = [mollie_json(:refund, status: "failed", amount: {value: "5.00", currency: "EUR"})]
    Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment_with_refunds(failed))
    assert_equal 0, charge.reload.amount_refunded
  end

  # == refund!

  test "refund! refunds the whole payment and syncs the charge" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    refund_stub = stub_mollie(:post, "payments/tr_7UhSN1zuXS/refunds", body: {amount: {value: "19.99", currency: "EUR"}}, fixture: :refund)
    get_stub = stub_payment_before_and_after_refund(after: {amountRefunded: {value: "19.99", currency: "EUR"}, amountRemaining: {value: "0.00", currency: "EUR"}})

    refund = nil
    assert_enqueued_emails(1) { refund = charge.refund! }

    assert_kind_of ::Mollie::Refund, refund
    assert_equal "re_4qqhO89gsT", refund.id
    assert_requested refund_stub, times: 1
    assert_requested get_stub, times: 2
    assert_equal 19_99, charge.amount_refunded
    assert charge.full_refund?
    assert_enqueued_email_with Pay::UserMailer, :refund, params: {pay_customer: @pay_customer, pay_charge: charge}
  end

  test "refund! refunds part of the payment" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    refund_stub = stub_mollie(:post, "payments/tr_7UhSN1zuXS/refunds",
      body: {amount: {value: "5.00", currency: "EUR"}, description: "Goodwill"},
      response: mollie_json(:refund, amount: {value: "5.00", currency: "EUR"}, description: "Goodwill"))
    stub_payment_before_and_after_refund(after: {amountRefunded: {value: "5.00", currency: "EUR"}, amountRemaining: {value: "14.99", currency: "EUR"}})

    refund = charge.refund!(5_00, description: "Goodwill")

    assert_requested refund_stub
    assert_equal BigDecimal("5.00"), refund.amount.value
    assert_equal 5_00, charge.amount_refunded
    assert charge.partial_refund?
  end

  test "refund! refunds what is left by default" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(amountRefunded: {value: "5.00", currency: "EUR"}))
    refund_stub = stub_mollie(:post, "payments/tr_7UhSN1zuXS/refunds", body: {amount: {value: "14.99", currency: "EUR"}}, fixture: :refund)
    stub_payment_before_and_after_refund(
      before: {amountRefunded: {value: "5.00", currency: "EUR"}, amountRemaining: {value: "14.99", currency: "EUR"}},
      after: {amountRefunded: {value: "19.99", currency: "EUR"}, amountRemaining: {value: "0.00", currency: "EUR"}}
    )

    charge.refund!

    assert_requested refund_stub
    assert charge.full_refund?
  end

  test "refund! counts the new refund while Mollie still has it pending" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    stub_mollie(:post, "payments/tr_7UhSN1zuXS/refunds", fixture: :refund)
    pending = {"_embedded" => {"refunds" => [mollie_json(:refund, amount: {value: "0.40", currency: "EUR"}, status: "pending")]}}
    stub_request(:get, "#{MOLLIE_API}/payments/tr_7UhSN1zuXS").with(query: PAYMENT_WITH_REFUNDS)
      .to_return(mollie_response(mollie_json(:payment)))
      .then.to_return(mollie_response(mollie_json(:payment, amountRemaining: {value: "19.59", currency: "EUR"}).merge(pending)))

    charge.refund!(40)

    assert_equal 40, charge.amount_refunded
    assert charge.partial_refund?
  end

  test "refund! leaves out refunds Mollie hasn't processed yet" do
    # A €5.00 refund is pending: Mollie doesn't count it in amountRefunded yet, but keeps it out of amountRemaining
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    refund_stub = stub_mollie(:post, "payments/tr_7UhSN1zuXS/refunds", body: {amount: {value: "14.99", currency: "EUR"}}, fixture: :refund)
    stub_payment_before_and_after_refund(before: {amountRemaining: {value: "14.99", currency: "EUR"}})

    error = assert_raises(Pay::Mollie::Error) { charge.refund!(19_99) }
    assert_equal "tr_7UhSN1zuXS has €14,99 left to refund, not €19,99", error.message

    charge.refund!

    assert_requested refund_stub, times: 1
  end

  test "refund! rejects more than is left to refund without refunding" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(amountRefunded: {value: "15.00", currency: "EUR"}))
    stub_payment_before_and_after_refund(before: {amountRefunded: {value: "15.00", currency: "EUR"}, amountRemaining: {value: "4.99", currency: "EUR"}})

    error = assert_raises(Pay::Mollie::Error) { charge.refund!(5_00) }
    assert_match "€4,99 left to refund, not €5,00", error.message
    assert_raises(Pay::Mollie::Error) { charge.refund!(0) }
    assert_raises(Pay::Mollie::Error) { charge.refund!(-1_00) }
    assert_not_requested :post, "#{MOLLIE_API}/payments/tr_7UhSN1zuXS/refunds"
  end

  test "refund! rejects a fully refunded charge" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment(amountRefunded: {value: "19.99", currency: "EUR"}))
    stub_payment_before_and_after_refund(before: {amountRefunded: {value: "19.99", currency: "EUR"}, amountRemaining: {value: "0.00", currency: "EUR"}})

    error = assert_raises(Pay::Mollie::Error) { charge.refund! }
    assert_match "nothing left to refund", error.message
    assert_not_requested :post, "#{MOLLIE_API}/payments/tr_7UhSN1zuXS/refunds"
  end

  test "refund! wraps Mollie's refusal and sends no email" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    stub_payment_before_and_after_refund
    stub_mollie_error(:post, "payments/tr_7UhSN1zuXS/refunds", status: 422, title: "Unprocessable Entity",
      detail: "The refund amount is higher than the remaining amount", field: "amount")

    error = nil
    assert_no_enqueued_emails { error = assert_raises(Pay::Mollie::Error) { charge.refund! } }
    assert_equal 422, error.status
    assert_equal "amount", error.field
    assert_equal 0, charge.reload.amount_refunded
  end

  test "refund! still returns the refund when the sync afterwards fails" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    stub_mollie(:post, "payments/tr_7UhSN1zuXS/refunds", fixture: :refund)
    stub_request(:get, "#{MOLLIE_API}/payments/tr_7UhSN1zuXS").with(query: PAYMENT_WITH_REFUNDS)
      .to_return(mollie_response(mollie_json(:payment)))
      .then.to_return(status: 503, body: {status: 503, title: "Service Unavailable", detail: "Down"}.to_json, headers: {"Content-Type" => "application/hal+json"})

    refund = nil
    assert_enqueued_emails(1) { refund = charge.refund! }

    assert_equal "re_4qqhO89gsT", refund.id
  end

  test "refund! doesn't send the refund email when refund emails are off" do
    charge = Pay::Mollie::Charge.sync("tr_7UhSN1zuXS", object: payment)
    stub_mollie(:post, "payments/tr_7UhSN1zuXS/refunds", fixture: :refund)
    stub_payment_before_and_after_refund(after: {amountRefunded: {value: "19.99", currency: "EUR"}})

    with_email_setting(:refund, false) do
      assert_no_enqueued_emails { charge.refund! }
    end
  end

  # == Unsupported

  test "capture and authorize aren't supported" do
    charge = @pay_customer.charges.create!(processor_id: "tr_1", amount: 19_99, currency: "eur")

    assert_raises(Pay::NotSupportedError) { charge.capture }
    assert_raises(Pay::NotSupportedError) { charge.authorize }
  end

  private

  # The paid first payment fixture, with overrides
  def payment(**overrides)
    mollie_object(::Mollie::Payment, :payment, **overrides)
  end

  # Stubs GET payment: `before` is what refund! checks (amountRemaining), `after` what the sync
  # after the refund sees; each overrides payment.json
  def stub_payment_before_and_after_refund(before: {}, after: before)
    stub_request(:get, "#{MOLLIE_API}/payments/tr_7UhSN1zuXS").with(query: PAYMENT_WITH_REFUNDS)
      .to_return(mollie_response(mollie_json(:payment, **before)))
      .then.to_return(mollie_response(mollie_json(:payment, **after)))
  end

  # The paid payment fixture with these refunds embedded (as fetched with embed: "refunds")
  def payment_with_refunds(refunds, **overrides)
    json = mollie_json(:payment, **overrides).merge("_embedded" => {"refunds" => refunds})
    ::Mollie::Payment.new(::Mollie::Util.nested_underscore_keys(json))
  end

  def mollie_response(json)
    {status: 200, body: json.to_json, headers: {"Content-Type" => "application/hal+json"}}
  end

  # Runs the block with Pay::Mollie::Subscription.find_for_payment answering through `finder`
  def with_find_for_payment(finder, &block)
    Pay::Mollie::Subscription.stub(:find_for_payment, finder, &block)
  end

  def with_email_setting(name, value)
    previous = Pay.emails.public_send(name)
    Pay.emails.public_send(:"#{name}=", value)
    yield
  ensure
    Pay.emails.public_send(:"#{name}=", previous)
  end
end
