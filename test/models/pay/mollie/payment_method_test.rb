require "test_helper"

class Pay::Mollie::PaymentMethodTest < ActiveSupport::TestCase
  CUSTOMER_ID = "cst_8wmqcHMN4U"
  ANY_MOLLIE_URL = %r{\Ahttps://api\.mollie\.com/v2/}

  setup do
    @pay_customer = create_mollie_customer(processor_id: CUSTOMER_ID)
  end

  # == sync

  test "sync mirrors a valid card mandate with brand, last4 and expiry" do
    stub = stub_mollie(:get, "customers/#{CUSTOMER_ID}/mandates/mdt_h3gAaD5zP", fixture: :mandate)

    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID)

    assert_requested stub
    assert_instance_of Pay::Mollie::PaymentMethod, payment_method
    assert payment_method.persisted?
    assert_equal @pay_customer, payment_method.customer
    assert_equal "mdt_h3gAaD5zP", payment_method.processor_id
    assert_equal "card", payment_method.payment_method_type
    assert_equal "Mastercard", payment_method.brand
    assert_equal "6787", payment_method.last4
    assert_equal "12", payment_method.exp_month
    assert_equal "2029", payment_method.exp_year
    assert_equal "valid", payment_method.mandate_status
    assert payment_method.default?
    assert_equal payment_method, @pay_customer.reload.default_payment_method
  end

  test "sync uses the mandate it is given without calling Mollie" do
    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))

    assert_equal "6787", payment_method.last4
  end

  test "sync is safe to run twice" do
    first = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))
    second = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))

    assert_equal first, second
    assert_equal 1, @pay_customer.payment_methods.count
    assert second.default?
  end

  test "sync updates the card details of an existing payment method" do
    Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))

    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID,
      object: mandate("mdt_h3gAaD5zP", details: {cardLabel: "Visa", cardNumber: "4242", cardExpiryDate: "2031-03-31"}))

    assert_equal "Visa", payment_method.brand
    assert_equal "4242", payment_method.last4
    assert_equal "3", payment_method.exp_month
    assert_equal "2031", payment_method.exp_year
  end

  test "sync returns nil for an unknown customer without calling Mollie" do
    assert_nil Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: "cst_unknown")
    assert_nil Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: nil)
    assert_equal 0, Pay::PaymentMethod.count
  end

  test "sync removes the payment method of an invalid mandate and returns nil" do
    Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", created_at: "2026-06-01T10:00:00+00:00"))

    result = Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", status: "invalid"))

    assert_nil result
    assert_equal ["mdt_old"], @pay_customer.payment_methods.pluck(:processor_id)
    assert @pay_customer.payment_methods.find_by(processor_id: "mdt_old").default?, "the remaining valid mandate becomes default"
  end

  test "sync of an invalid mandate without a local record creates nothing" do
    assert_nil Pay::Mollie::PaymentMethod.sync("mdt_x", customer_id: CUSTOMER_ID, object: mandate("mdt_x", status: "invalid"))
    assert_equal 0, @pay_customer.payment_methods.count
  end

  test "sync makes the most recently created valid mandate the default" do
    older = Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    newer = Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", created_at: "2026-06-01T10:00:00+00:00"))

    assert newer.default?
    refute older.reload.default?

    # Syncing the older one again doesn't take the default back
    older = Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    refute older.default?
    assert newer.reload.default?
    assert_equal 1, @pay_customer.payment_methods.where(default: true).count
  end

  test "sync keeps a pending mandate but does not make it default over a valid one" do
    Pay::Mollie::PaymentMethod.sync("mdt_card", customer_id: CUSTOMER_ID, object: mandate("mdt_card", created_at: "2026-01-01T10:00:00+00:00"))

    pending = Pay::Mollie::PaymentMethod.sync("mdt_sepa", customer_id: CUSTOMER_ID,
      object: mandate("mdt_sepa", status: "pending", method: "directdebit", details: {cardHolder: nil, cardNumber: nil, cardLabel: nil, cardExpiryDate: nil}, created_at: "2026-06-01T10:00:00+00:00"))

    assert_equal "directdebit", pending.payment_method_type
    assert_equal "pending", pending.mandate_status
    assert_nil pending.last4
    assert_nil pending.exp_year
    refute pending.default?
    assert @pay_customer.payment_methods.find_by(processor_id: "mdt_card").default?
  end

  test "an explicit make_default! choice survives later syncs" do
    chosen = Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    Pay::Mollie::PaymentMethod.sync("mdt_mid", customer_id: CUSTOMER_ID, object: mandate("mdt_mid", created_at: "2026-03-01T10:00:00+00:00"))
    stub_subscriptions_list

    chosen.make_default!
    newer = Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", created_at: "2026-06-01T10:00:00+00:00"))

    refute newer.default?
    assert chosen.reload.default?
    assert_equal "mdt_old", @pay_customer.reload.mollie_default_mandate_id
  end

  test "the newest valid mandate becomes default again when the chosen one turns invalid" do
    chosen = Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    newer = Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", created_at: "2026-06-01T10:00:00+00:00"))
    stub_subscriptions_list
    chosen.make_default!

    Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", status: "invalid"))

    assert newer.reload.default?
    assert_nil @pay_customer.reload.mollie_default_mandate_id
  end

  test "sync wraps Mollie errors" do
    stub_mollie_error(:get, "customers/#{CUSTOMER_ID}/mandates/mdt_missing", status: 404, title: "Not Found")

    error = assert_raises(Pay::Mollie::Error) { Pay::Mollie::PaymentMethod.sync("mdt_missing", customer_id: CUSTOMER_ID) }
    assert error.not_found?
  end

  # == api_record

  test "api_record fetches the mandate with the customer id" do
    payment_method = @pay_customer.payment_methods.create!(processor_id: "mdt_h3gAaD5zP")
    stub = stub_mollie(:get, "customers/#{CUSTOMER_ID}/mandates/mdt_h3gAaD5zP", fixture: :mandate)

    record = payment_method.api_record

    assert_instance_of ::Mollie::Customer::Mandate, record
    assert_equal "mdt_h3gAaD5zP", record.id
    assert_requested stub
  end

  # == make_default!

  test "make_default! moves only active Mollie subscriptions to the mandate" do
    old_card = Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    new_card = Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", created_at: "2026-06-01T10:00:00+00:00"))
    stub_subscriptions_list(
      [subscription("sub_active", mandate_id: "mdt_new"), subscription("sub_canceled", status: "canceled", mandate_id: "mdt_new")],
      [subscription("sub_active2", mandate_id: nil), subscription("sub_suspended", status: "suspended", mandate_id: "mdt_new"),
        subscription("sub_pending", status: "pending", mandate_id: "mdt_new"), subscription("sub_completed", status: "completed", mandate_id: "mdt_new")]
    )
    patch_active = stub_subscription_patch("sub_active")
    patch_active2 = stub_subscription_patch("sub_active2")

    result = old_card.make_default!

    assert_equal old_card, result
    assert_requested patch_active, times: 1
    assert_requested(:patch, "#{MOLLIE_API}/customers/#{CUSTOMER_ID}/subscriptions/sub_active") { |request| JSON.parse(request.body) == {"mandateId" => "mdt_old"} }
    assert_requested patch_active2, times: 1
    assert_requested :patch, ANY_MOLLIE_URL, times: 2 # no other subscription was touched
    assert result.default?
    refute new_card.reload.default?
    assert_equal "mdt_old", @pay_customer.reload.mollie_default_mandate_id
    assert_equal old_card, @pay_customer.default_payment_method
  end

  test "make_default! leaves subscriptions already on the mandate alone and is safe to run twice" do
    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))
    list = stub_subscriptions_list([subscription("sub_rVKGtNd6s3", mandate_id: "mdt_h3gAaD5zP")])
    any_patch = stub_request(:patch, ANY_MOLLIE_URL)

    payment_method.make_default!
    payment_method.make_default!

    assert_requested list, times: 2
    assert_not_requested any_patch
    assert payment_method.reload.default?
    assert_equal "mdt_h3gAaD5zP", @pay_customer.reload.mollie_default_mandate_id
  end

  test "make_default! keeps the local choice when Mollie rejects the update" do
    old_card = Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    new_card = Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", created_at: "2026-06-01T10:00:00+00:00"))
    stub_subscriptions_list([subscription("sub_active", mandate_id: "mdt_new")])
    stub_mollie_error(:patch, "customers/#{CUSTOMER_ID}/subscriptions/sub_active", status: 422, title: "Unprocessable Entity", field: "mandateId")

    error = assert_raises(Pay::Mollie::Error) { old_card.make_default! }

    assert_equal 422, error.status
    assert new_card.reload.default?
    refute old_card.reload.default?
    assert_nil @pay_customer.reload.mollie_default_mandate_id
  end

  test "make_default! refuses a customer without a Mollie customer id instead of listing all subscriptions" do
    pay_customer = create_mollie_customer(processor_id: nil)
    payment_method = pay_customer.payment_methods.create!(processor_id: "mdt_x", mandate_status: "valid")

    assert_raises(Pay::Mollie::Error) { payment_method.make_default! }
  end

  # == detach

  test "detach refuses to remove the only valid mandate while a subscription renews" do
    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))
    @pay_customer.subscriptions.create!(processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active")
    delete = stub_request(:delete, ANY_MOLLIE_URL)

    error = assert_raises(Pay::Mollie::Error) { payment_method.detach }

    assert_match(/only valid payment method/, error.message)
    assert_not_requested delete
    assert payment_method.reload.persisted?
  end

  test "detach also refuses while the only subscription is past due" do
    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))
    @pay_customer.subscriptions.create!(processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "past_due")

    assert_raises(Pay::Mollie::Error) { payment_method.detach }
  end

  test "detach revokes the mandate when another valid mandate remains" do
    old_card = Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    new_card = Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", created_at: "2026-06-01T10:00:00+00:00"))
    @pay_customer.subscriptions.create!(processor_id: "sub_rVKGtNd6s3", name: "default", processor_plan: "basic_monthly", status: "active")
    delete = stub_mollie(:delete, "customers/#{CUSTOMER_ID}/mandates/mdt_new", status: 204)

    assert new_card.detach

    assert_requested delete
    refute Pay::PaymentMethod.exists?(new_card.id)
    assert old_card.reload.default?, "the remaining mandate becomes default"
  end

  test "detach revokes the only mandate when no subscription renews" do
    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))
    @pay_customer.subscriptions.create!(processor_id: "sub_1", name: "default", processor_plan: "basic_monthly", status: "canceled", ends_at: 1.day.ago)
    @pay_customer.subscriptions.create!(processor_id: "sub_2", name: "other", processor_plan: "basic_monthly", status: "active", ends_at: 1.week.from_now)
    delete = stub_mollie(:delete, "customers/#{CUSTOMER_ID}/mandates/mdt_h3gAaD5zP", status: 204)

    payment_method.detach

    assert_requested delete
    assert_equal 0, @pay_customer.payment_methods.count
    assert_nil @pay_customer.reload.default_payment_method
  end

  test "detach forgets the customer's explicit choice" do
    chosen = Pay::Mollie::PaymentMethod.sync("mdt_old", customer_id: CUSTOMER_ID, object: mandate("mdt_old", created_at: "2026-01-01T10:00:00+00:00"))
    other = Pay::Mollie::PaymentMethod.sync("mdt_new", customer_id: CUSTOMER_ID, object: mandate("mdt_new", created_at: "2026-06-01T10:00:00+00:00"))
    stub_subscriptions_list
    chosen.make_default!
    stub_mollie(:delete, "customers/#{CUSTOMER_ID}/mandates/mdt_old", status: 204)

    chosen.detach

    assert_nil @pay_customer.reload.mollie_default_mandate_id
    assert other.reload.default?
  end

  test "detach removes the payment method when the mandate is already gone at Mollie" do
    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))
    stub_mollie_error(:delete, "customers/#{CUSTOMER_ID}/mandates/mdt_h3gAaD5zP", status: 404, title: "Not Found")

    payment_method.detach

    assert_equal 0, @pay_customer.payment_methods.count
  end

  test "detach keeps the payment method when Mollie rejects the call" do
    payment_method = Pay::Mollie::PaymentMethod.sync("mdt_h3gAaD5zP", customer_id: CUSTOMER_ID, object: mandate("mdt_h3gAaD5zP"))
    stub_mollie_error(:delete, "customers/#{CUSTOMER_ID}/mandates/mdt_h3gAaD5zP", status: 500, title: "Internal Server Error")

    assert_raises(Pay::Mollie::Error) { payment_method.detach }
    assert_equal 1, @pay_customer.payment_methods.count
  end

  private

  def mandate(id, **overrides)
    mollie_object(::Mollie::Customer::Mandate, :mandate, id: id, **overrides)
  end

  def subscription(id, status: "active", mandate_id: "mdt_h3gAaD5zP")
    mollie_json(:subscription, id: id, status: status).merge("mandateId" => mandate_id)
  end

  # Stubs listing the customer's subscriptions, one page per argument (page 1 links to page 2, …).
  def stub_subscriptions_list(*pages)
    pages = [[]] if pages.empty?
    stubs = pages.each_with_index.map do |items, index|
      json = mollie_json(:subscriptions_list)
      json["_embedded"]["subscriptions"] = items
      json["count"] = items.size
      json["_links"]["next"] = {"href" => "#{MOLLIE_API}/customers/#{CUSTOMER_ID}/subscriptions?from=page#{index + 2}&limit=250", "type" => "application/hal+json"} if index < pages.size - 1
      query = index.zero? ? {limit: "250"} : {from: "page#{index + 1}", limit: "250"}
      stub_mollie(:get, "customers/#{CUSTOMER_ID}/subscriptions", query: query, response: json)
    end
    stubs.first
  end

  def stub_subscription_patch(id)
    stub_mollie(:patch, "customers/#{CUSTOMER_ID}/subscriptions/#{id}", body: {mandateId: "mdt_old"}, response: mollie_json(:subscription, id: id, mandateId: "mdt_old"))
  end
end
