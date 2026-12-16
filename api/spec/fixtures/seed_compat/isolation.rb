# frozen_string_literal: true

# Checks run by each seed child process before it connects to anything: every
# database configuration this Rails environment resolved (primary, and in
# production cache, queue and cable) is the one disposable database the spec
# created, and no credential or routing setting arrived from anywhere but the
# spec (boot_shim.rb keeps a developer's api/.env out).
module SeedCompatIsolation
  SENSITIVE_ENV = /DATABASE_URL|API_KEY|SECRET|TOKEN|PASSWORD|ACCESS_KEY|\A(R2|RESEND|CLERK|AWS|SENTRY|POSTHOG|OPENROUTER|WORKOS|PG)_?/

  module_function

  def verify!
    abort "seed isolation: boot_shim.rb did not stop Dotenv.load" unless defined?(SeedCompatBootShim) && SeedCompatBootShim.applied?
    database, host, port = ENV.fetch("SEED_COMPAT_TARGET").split("|")
    configs = ActiveRecord::Base.configurations.configs_for(env_name: Rails.env)
    abort "seed isolation: no database configuration for #{Rails.env}" if configs.empty?
    configs.each do |config|
      hash = config.configuration_hash
      resolved = [ hash[:database].to_s, (hash[:host].presence || "localhost").to_s, (hash[:port] || 5432).to_s ]
      abort "seed isolation: #{config.name} resolves to another database" unless resolved == [ database, host, port ]
    end
    provided = ENV.fetch("SEED_COMPAT_PROVIDED_ENV").split(",") + %w[SEED_COMPAT_PROVIDED_ENV SEED_COMPAT_TARGET SEED_COMPAT_OUTBOUND_LOG]
    leaked = ENV.keys.grep(SENSITIVE_ENV) - provided
    abort "seed isolation: unexpected settings #{leaked.sort.join(', ')}" if leaked.any?
    { "configs" => configs.map(&:name), "target" => database }
  end
end
