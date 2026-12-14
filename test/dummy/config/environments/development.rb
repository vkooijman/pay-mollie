Rails.application.configure do
  config.enable_reloading = true
  config.eager_load = false
  config.consider_all_requests_local = true
  config.cache_store = :null_store
  # Emails are kept in memory and shown on /activity
  config.action_mailer.delivery_method = :test
  config.active_job.queue_adapter = :async
  # Mollie reaches the webhook through a tunnel (bin/dev)
  config.hosts += [".trycloudflare.com", ".ngrok-free.app", ".ngrok.app"]
  config.action_mailer.default_url_options = {host: "localhost", port: 3000}
  config.active_support.deprecation = :log
  config.active_record.migration_error = :page_load
end
