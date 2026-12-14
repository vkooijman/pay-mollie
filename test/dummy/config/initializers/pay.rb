require "mail" # Pay.support_email= needs the Mail constant

Pay.setup do |config|
  config.application_name = "Pay Mollie Dummy"
  config.business_name = "Pay Mollie Dummy"
  config.support_email = "support@example.com"
  config.enabled_processors << :mollie
end

# Plans used by the dummy app and the tests. In a real app these usually come from the database.
DUMMY_PLANS = {
  "basic_monthly" => {amount: 19_99, currency: "EUR", interval: "1 month", description: "Basic (monthly)"},
  "basic_yearly" => {amount: 199_00, currency: "EUR", interval: "12 months", description: "Basic (yearly)"},
  "daily" => {amount: 1_00, currency: "EUR", interval: "1 day", description: "Daily test plan"},
  "daily_plus" => {amount: 2_00, currency: "EUR", interval: "1 day", description: "Daily plus test plan"}
}.freeze

Pay::Mollie.plan_resolver = ->(processor_plan) { DUMMY_PLANS[processor_plan] }
