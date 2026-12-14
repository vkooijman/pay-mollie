source "https://rubygems.org"

gemspec

# CI runs a Rails x Ruby matrix through RAILS_VERSION (for example "7.2" or "8.1").
rails_version = ENV.fetch("RAILS_VERSION", "8.1")
gem "rails", "~> #{rails_version}.0"
# Rails 7.2 passes options that json 3 no longer accepts
gem "json", "< 3" if Gem::Version.new(rails_version) < Gem::Version.new("8.0")

gem "sqlite3", ">= 2.1"
gem "puma"

group :development, :test do
  gem "standard", "~> 1.40", require: false
  gem "debug", ">= 1.0.0"
end

group :test do
  gem "minitest", "~> 5.25"
  gem "webmock", "~> 3.24"
  gem "vcr", "~> 6.3"
end
