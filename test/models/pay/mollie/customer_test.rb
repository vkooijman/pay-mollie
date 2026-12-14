require "test_helper"

class Pay::Mollie::CustomerTest < ActiveSupport::TestCase
  test "set_payment_processor_returns_a_mollie_customer" do
    user = User.create!(email: "ann@example.com", name: "Ann Example")
    pay_customer = user.set_payment_processor(:mollie)

    assert_instance_of Pay::Mollie::Customer, pay_customer
    assert_equal "mollie", pay_customer.processor
    assert pay_customer.mollie?
    assert_includes Pay::Customer.mollie, pay_customer
  end

  test "mollie_scopes_and_predicates_on_charges_and_subscriptions" do
    pay_customer = create_mollie_customer
    subscription = pay_customer.subscriptions.create!(processor_id: "sub_1", name: "default", processor_plan: "basic_monthly", status: "active")
    charge = pay_customer.charges.create!(processor_id: "tr_1", amount: 1999, currency: "eur")

    assert_instance_of Pay::Mollie::Subscription, subscription
    assert_instance_of Pay::Mollie::Charge, charge
    assert subscription.mollie?
    assert charge.mollie?
    assert_includes Pay::Subscription.mollie, subscription
    assert_includes Pay::Charge.mollie, charge
    assert_empty Pay::Subscription.mollie.where.not(id: subscription.id)
  end

  test "associations_use_the_mollie_classes" do
    pay_customer = create_mollie_customer
    payment_method = pay_customer.payment_methods.create!(processor_id: "mdt_1", default: true)

    assert_instance_of Pay::Mollie::PaymentMethod, payment_method
    assert_equal payment_method, pay_customer.default_payment_method
  end

  test "api_record_fetches_an_existing_mollie_customer" do
    pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
    stub = stub_mollie(:get, "customers/cst_8wmqcHMN4U", fixture: :customer)

    mollie_customer = pay_customer.api_record

    assert_instance_of ::Mollie::Customer, mollie_customer
    assert_equal "cst_8wmqcHMN4U", mollie_customer.id
    assert_requested stub
  end

  test "api_record_creates_a_mollie_customer_when_there_is_none" do
    pay_customer = create_mollie_customer(processor_id: nil, email: "ann@example.com", name: "Ann Example")
    stub = stub_mollie(:post, "customers",
      body: {name: "Ann Example", email: "ann@example.com", metadata: {pay_customer_id: pay_customer.id}},
      fixture: :customer)

    mollie_customer = pay_customer.api_record

    assert_equal "cst_8wmqcHMN4U", mollie_customer.id
    assert_equal "cst_8wmqcHMN4U", pay_customer.reload.processor_id
    assert_requested stub, times: 1
  end

  test "api_record_does_not_create_a_second_customer" do
    pay_customer = create_mollie_customer(processor_id: nil)
    create = stub_mollie(:post, "customers", fixture: :customer)
    get = stub_mollie(:get, "customers/cst_8wmqcHMN4U", fixture: :customer)

    pay_customer.api_record
    pay_customer.api_record

    assert_requested create, times: 1
    assert_requested get, times: 1
  end

  test "api_record_takes_no_lock_when_the_customer_exists" do
    pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
    stub = stub_mollie(:get, "customers/cst_8wmqcHMN4U", fixture: :customer)

    pay_customer.stub(:with_lock, ->(*) { flunk "api_record should not lock to fetch an existing customer" }) do
      pay_customer.api_record
    end
    assert_requested stub
  end

  test "api_record_wraps_mollie_errors" do
    pay_customer = create_mollie_customer(processor_id: "cst_gone")
    stub_mollie_error(:get, "customers/cst_gone", status: 404, title: "Not Found", detail: "No customer exists with token cst_gone.")

    error = assert_raises(Pay::Mollie::Error) { pay_customer.api_record }
    assert error.not_found?
    assert_match "No customer exists", error.message
  end

  test "update_api_record_sends_name_and_email" do
    pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U", email: "ann@example.com", name: "Ann Example")
    stub = stub_mollie(:patch, "customers/cst_8wmqcHMN4U", body: {name: "Ann Example", email: "ann@example.com", locale: "nl_NL"}, fixture: :customer)

    pay_customer.update_api_record(locale: "nl_NL")

    assert_requested stub
  end

  test "update_api_record_creates_the_customer_first_when_needed" do
    pay_customer = create_mollie_customer(processor_id: nil)
    create = stub_mollie(:post, "customers", fixture: :customer)
    update = stub_mollie(:patch, "customers/cst_8wmqcHMN4U", fixture: :customer)

    pay_customer.update_api_record

    assert_requested create
    assert_requested update
  end

  test "update_api_record_wraps_mollie_errors" do
    pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U")
    stub_mollie_error(:patch, "customers/cst_8wmqcHMN4U", status: 422, title: "Unprocessable Entity", detail: "The email is invalid", field: "email")

    error = assert_raises(Pay::Mollie::Error) { pay_customer.update_api_record }
    assert_equal "email", error.field
  end

  test "changing_the_owners_email_updates_the_mollie_customer" do
    pay_customer = create_mollie_customer(processor_id: "cst_8wmqcHMN4U", email: "ann@example.com")
    stub = stub_mollie(:patch, "customers/cst_8wmqcHMN4U", body: {email: "new@example.com"}, fixture: :customer)

    perform_enqueued_jobs do
      pay_customer.owner.update!(email: "new@example.com")
    end

    assert_requested stub
  end

  test "adding_payment_methods_directly_is_not_supported" do
    pay_customer = create_mollie_customer

    assert_raises(Pay::NotSupportedError) { pay_customer.add_payment_method("mdt_1") }
    assert_raises(Pay::NotSupportedError) { pay_customer.update_payment_method("mdt_1") }
  end

  test "api_record_creates_a_customer_in_mollie_test_mode" do
    with_mollie_cassette("customer/create_and_fetch") do
      pay_customer = create_mollie_customer(processor_id: nil, email: "vcr-customer@example.com", name: "VCR Customer")

      created = pay_customer.api_record
      assert_match(/\Acst_/, created.id)
      assert_equal "vcr-customer@example.com", created.email
      assert_equal "test", created.mode

      fetched = pay_customer.reload.api_record
      assert_equal created.id, fetched.id
    end
  end
end
