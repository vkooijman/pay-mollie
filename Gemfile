source "https://rubygems.org"

gemspec

# CI runs a Rails x Ruby matrix through RAILS_VERSION (for example "8.1").
rails_version = ENV.fetch("RAILS_VERSION", "8.1")
gem "rails", "~> #{rails_version}.0"

gem "sqlite3", ">= 2.1"
gem "puma"

group :development, :test do
  gem "standard", "~> 1.40", require: false
  gem "debug", ">= 1.0.0"
  gem "yard", "~> 0.9", require: false
end

group :test do
  gem "minitest", "~> 6.1"
  gem "minitest-mock", "~> 5.27" # Minitest::Mock and stub, a separate gem since minitest 6
  gem "webmock", "~> 5.1"
  gem "vcr", "~> 6.3"
end
