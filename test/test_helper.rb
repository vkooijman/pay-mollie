ENV["RAILS_ENV"] = "test"
# Tests replay VCR cassettes, so they don't need a real key. Set MOLLIE_API_KEY=test_… only to
# record new cassettes against Mollie test mode.
ENV["MOLLIE_API_KEY"] = "test_dummy_api_key_for_replaying_cassettes" if ENV["MOLLIE_API_KEY"].to_s.empty?
ENV["MOLLIE_WEBHOOK_TOKEN"] ||= "test_webhook_token"

require_relative "../test/dummy/config/environment"
ActiveRecord::Migrator.migrations_paths = [File.expand_path("../test/dummy/db/migrate", __dir__)]
require "rails/test_help"
require "minitest/mock"
require "webmock/minitest"
require "vcr"

Dir[File.expand_path("support/**/*.rb", __dir__)].sort.each { |file| require file }

if ActiveSupport::TestCase.respond_to?(:fixture_paths=)
  ActiveSupport::TestCase.fixture_paths = [File.expand_path("fixtures", __dir__)]
  ActionDispatch::IntegrationTest.fixture_paths = ActiveSupport::TestCase.fixture_paths
  ActiveSupport::TestCase.file_fixture_path = File.expand_path("fixtures/files", __dir__)
  ActiveSupport::TestCase.fixtures :all
end

class ActiveSupport::TestCase
  include MollieTestHelpers
  include VcrTestHelpers
  include ActiveJob::TestHelper
end
