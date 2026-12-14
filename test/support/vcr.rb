# VCR records real Mollie test-mode responses. Never record live keys: the API key and the
# Authorization header are replaced in every cassette.
VCR.configure do |config|
  config.cassette_library_dir = File.expand_path("../vcr_cassettes", __dir__)
  config.hook_into :webmock
  config.ignore_localhost = true
  config.default_cassette_options = {
    record: :once,
    match_requests_on: [:method, :uri]
  }

  config.filter_sensitive_data("<MOLLIE_API_KEY>") { ENV["MOLLIE_API_KEY"] }
  config.filter_sensitive_data("<MOLLIE_WEBHOOK_TOKEN>") { ENV["MOLLIE_WEBHOOK_TOKEN"] }
  config.before_record do |interaction|
    interaction.request.headers["Authorization"] = ["Bearer <MOLLIE_API_KEY>"] if interaction.request.headers.key?("Authorization")
    interaction.request.headers.delete("User-Agent")
  end

  config.before_record do
    raise "Refusing to record a VCR cassette with a live Mollie key" if ENV["MOLLIE_API_KEY"].to_s.start_with?("live_")
  end
end

module VcrTestHelpers
  # Runs the block inside a VCR cassette. When the cassette doesn't exist yet and no real Mollie
  # test key is set, the test is skipped instead of failing, so the suite runs for everyone.
  # Record with: MOLLIE_API_KEY=test_… bin/rails test <file>
  #
  # Use fixed data (emails, names) in recorded tests so replays are deterministic.
  def with_mollie_cassette(name, **options, &block)
    path = File.join(VCR.configuration.cassette_library_dir, "#{name}.yml")
    real_key = ENV["MOLLIE_API_KEY"].to_s.start_with?("test_") && !ENV["MOLLIE_API_KEY"].include?("dummy")
    skip "No VCR cassette #{name}.yml; record it with MOLLIE_API_KEY=test_…" unless File.exist?(path) || real_key

    VCR.use_cassette(name, **options, &block)
  end
end
