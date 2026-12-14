require "test_helper"

class Pay::Mollie::AmountTest < ActiveSupport::TestCase
  test "to_mollie_formats_the_currency_decimals" do
    assert_equal({value: "19.99", currency: "EUR"}, Pay::Mollie::Amount.to_mollie(1999, "eur"))
    assert_equal({value: "10.00", currency: "EUR"}, Pay::Mollie::Amount.to_mollie(1000, "EUR"))
    assert_equal({value: "0.00", currency: "EUR"}, Pay::Mollie::Amount.to_mollie(0, :eur))
    assert_equal({value: "1999", currency: "JPY"}, Pay::Mollie::Amount.to_mollie(1999, "jpy"))
    assert_equal({value: "1.999", currency: "KWD"}, Pay::Mollie::Amount.to_mollie(1999, "kwd"))
  end

  test "to_subunits_reads_mollie_amounts" do
    assert_equal 1999, Pay::Mollie::Amount.to_subunits(::Mollie::Amount.new("value" => "19.99", "currency" => "EUR"))
    assert_equal 1999, Pay::Mollie::Amount.to_subunits({"value" => "1999", "currency" => "JPY"})
    assert_equal 1999, Pay::Mollie::Amount.to_subunits({value: "1.999", currency: "KWD"})
    assert_nil Pay::Mollie::Amount.to_subunits(nil)
  end

  test "round_trips" do
    {"eur" => [0, 1, 99, 1999, 123_456], "jpy" => [0, 1, 1999], "kwd" => [0, 1, 1999, 10_000]}.each do |currency, amounts|
      amounts.each do |subunits|
        assert_equal subunits, Pay::Mollie::Amount.to_subunits(Pay::Mollie::Amount.to_mollie(subunits, currency)), "#{subunits} #{currency}"
      end
    end
  end

  test "to_mollie_requires_a_currency" do
    assert_raises(ArgumentError) { Pay::Mollie::Amount.to_mollie(100, nil) }
  end
end
