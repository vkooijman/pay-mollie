require_relative "lib/pay/mollie/version"

Gem::Specification.new do |spec|
  spec.name = "pay-mollie"
  spec.version = Pay::Mollie::VERSION
  spec.authors = ["Vincent Kooijman"]
  spec.homepage = "https://github.com/vkooijman/pay-mollie"
  spec.summary = "Mollie payment processor for the Pay gem"
  spec.description = "Adds Mollie (https://www.mollie.com) as a payment processor to Pay (https://github.com/pay-rails/pay): subscriptions paid by card through Mollie's hosted checkout, kept in sync by webhooks."
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata["bug_tracker_uri"] = "#{spec.homepage}/issues"
  spec.metadata["documentation_uri"] = "https://rubydoc.info/gems/pay-mollie"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir["{app,config,lib}/**/*", "docs/*.md", "LICENSE", "README.md", "CHANGELOG.md"]
  end

  spec.add_dependency "pay", ">= 13.0", "< 14"
  spec.add_dependency "mollie-api-ruby", "~> 4.19"
  spec.add_dependency "rails", ">= 8.1", "< 9"
end
