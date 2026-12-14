# The demo pages' development setup (docs/development.md). Nothing here runs in tests.

# Recent pay-mollie events, shown on /activity. Kept in memory: a restart clears it.
module DemoActivity
  EVENTS = []
  MUTEX = Mutex.new

  def self.record(name, payload)
    summary = case payload
    when ::Mollie::Payment
      [payload.id, payload.status, payload.sequence_type, "€#{payload.amount&.value}", payload.subscription_id].compact.join(" · ")
    when Hash then payload.to_h.to_s
    else payload.to_s
    end
    MUTEX.synchronize do
      EVENTS << {at: Time.current, name: name.delete_prefix("pay."), summary: summary.truncate(300)}
      EVENTS.shift while EVENTS.size > 100
    end
  end

  def self.events
    MUTEX.synchronize { EVENTS.reverse }
  end
end

return unless Rails.env.development?

if ENV["MOLLIE_API_KEY"].to_s.start_with?("live_")
  raise "The dummy app only runs against Mollie test mode: use a test_ API key"
end

# Mollie can't reach localhost, so webhooks go through a tunnel; bin/dev starts one and sets this
Pay::Mollie.webhook_host = ENV["MOLLIE_WEBHOOK_HOST"].presence

# The secret in the webhook URL. Kept in tmp/ so payments created before a restart still verify.
ENV["MOLLIE_WEBHOOK_TOKEN"] ||= begin
  file = Rails.root.join("tmp/mollie_webhook_token")
  unless file.exist?
    FileUtils.mkdir_p(file.dirname)
    file.write(SecureRandom.hex(16))
  end
  file.read.strip
end

ActiveSupport::Notifications.subscribe(/\Apay\.mollie\./) do |name, _start, _finish, _id, payload|
  DemoActivity.record(name, payload)
end
