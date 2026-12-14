require "test_helper"

# Pay::Mollie::Customer#sync_payment_methods ([pay-mollie] 4)
class Pay::Mollie::CustomerPaymentMethodsTest < ActiveSupport::TestCase
  CUSTOMER_ID = "cst_8wmqcHMN4U"

  setup do
    @pay_customer = create_mollie_customer(processor_id: CUSTOMER_ID)
  end

  test "sync_payment_methods mirrors the customer's mandates" do
    stub = stub_mollie(:get, "customers/#{CUSTOMER_ID}/mandates", query: {limit: "250"}, fixture: :mandates_list)

    payment_methods = @pay_customer.sync_payment_methods

    assert_requested stub
    assert_equal ["mdt_h3gAaD5zP"], payment_methods.map(&:processor_id)
    payment_method = payment_methods.first
    assert_equal ["card", "Mastercard", "6787", "12", "2029"], payment_method.values_at(:payment_method_type, :brand, :last4, :exp_month, :exp_year)
    assert payment_method.default?
  end

  test "sync_payment_methods reconciles additions and removals across pages" do
    kept = @pay_customer.payment_methods.create!(processor_id: "mdt_kept", default: true, brand: "Visa", mandate_status: "valid")
    @pay_customer.payment_methods.create!(processor_id: "mdt_gone", default: false, mandate_status: "valid")
    @pay_customer.payment_methods.create!(processor_id: "mdt_revoked", default: false, mandate_status: "valid")
    stub_mandates_list(
      [mandate("mdt_kept", createdAt: "2026-01-01T10:00:00+00:00"), mandate("mdt_revoked", status: "invalid")],
      [mandate("mdt_added", createdAt: "2026-06-01T10:00:00+00:00", details: {cardNumber: "4242", cardLabel: "Visa"})]
    )

    payment_methods = @pay_customer.sync_payment_methods

    assert_equal ["mdt_added", "mdt_kept"], payment_methods.map(&:processor_id).sort
    assert_equal "Mastercard", kept.reload.brand, "existing records are updated"
    added = @pay_customer.payment_methods.find_by!(processor_id: "mdt_added")
    assert_equal "4242", added.last4
    assert added.default?, "the newest valid mandate is the default"
    refute kept.default?
  end

  test "sync_payment_methods removes every payment method when the customer has no mandates" do
    @pay_customer.payment_methods.create!(processor_id: "mdt_gone", default: true, mandate_status: "valid")
    stub_mandates_list([])

    assert_empty @pay_customer.sync_payment_methods
    assert_equal 0, @pay_customer.payment_methods.count
    assert_nil @pay_customer.reload.default_payment_method
  end

  test "sync_payment_methods keeps the customer's explicit default" do
    @pay_customer.payment_methods.create!(processor_id: "mdt_chosen", default: true, mandate_status: "valid")
    @pay_customer.update!(mollie_default_mandate_id: "mdt_chosen")
    stub_mandates_list([mandate("mdt_chosen", createdAt: "2026-01-01T10:00:00+00:00"), mandate("mdt_newer", createdAt: "2026-06-01T10:00:00+00:00")])

    @pay_customer.sync_payment_methods

    assert_equal "mdt_chosen", @pay_customer.reload.default_payment_method.processor_id
  end

  test "sync_payment_methods is safe to run twice" do
    stub_mollie(:get, "customers/#{CUSTOMER_ID}/mandates", query: {limit: "250"}, fixture: :mandates_list)

    @pay_customer.sync_payment_methods
    @pay_customer.sync_payment_methods

    assert_equal 1, @pay_customer.payment_methods.count
    assert @pay_customer.payment_methods.first.default?
  end

  test "sync_payment_methods does nothing for a customer not yet created at Mollie" do
    pay_customer = create_mollie_customer(processor_id: nil)

    assert_equal [], pay_customer.sync_payment_methods
  end

  test "sync_payment_methods wraps Mollie errors" do
    stub_mollie_error(:get, "customers/#{CUSTOMER_ID}/mandates?limit=250", status: 401, title: "Unauthorized")

    assert_raises(Pay::Mollie::Error) { @pay_customer.sync_payment_methods }
  end

  private

  def mandate(id, **overrides)
    mollie_json(:mandate, id: id, **overrides)
  end

  # Stubs listing the customer's mandates, one page per argument (page 1 links to page 2, …).
  def stub_mandates_list(*pages)
    pages.each_with_index.map do |items, index|
      json = mollie_json(:mandates_list)
      json["_embedded"]["mandates"] = items
      json["count"] = items.size
      json["_links"]["next"] = {"href" => "#{MOLLIE_API}/customers/#{CUSTOMER_ID}/mandates?from=page#{index + 2}&limit=250", "type" => "application/hal+json"} if index < pages.size - 1
      query = index.zero? ? {limit: "250"} : {from: "page#{index + 1}", limit: "250"}
      stub_mollie(:get, "customers/#{CUSTOMER_ID}/mandates", query: query, response: json)
    end
  end
end
