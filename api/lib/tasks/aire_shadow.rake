# frozen_string_literal: true

namespace :aire_shadow do
  preflight = lambda do
    # Use the test boot profile even on the isolated drill host. No workers,
    # live adapters, production deploys or implicit database selection.
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    host, database = config.values_at(:host, :database)
    local = host == "localhost" && database == "cornerstone_payroll_test_p318_shadow" && config[:port].to_i == 5432
    neon = host.to_s.match?(/\Aep-[a-z0-9-]+\.[a-z0-9.-]+\.neon\.tech\z/) && !host.include?("-pooler") &&
      host == ENV["SHADOW_RESTORE_HOST"] && database == ENV["SHADOW_RESTORE_DATABASE"] &&
      database.to_s.match?(/\A[a-zA-Z0-9_-]+\z/) && config[:sslmode] == "verify-full"
    off = %w[0 false off no]
    flags = %w[WRITE_ENABLED LIVE_MAIL_ENABLED PORTAL_EMAIL_NOTIFICATIONS_ENABLED SOLID_QUEUE_IN_PUMA]
    keys = %w[RESEND_API_KEY CLERK_SECRET_KEY OPENROUTER_API_KEY CLICKSEND_API_KEY TWILIO_AUTH_TOKEN
      SENTRY_DSN PGSERVICE PGHOSTADDR]
    abort "AIRE shadow requires an isolated, outbound-disabled test runtime" unless Rails.env.test? &&
      ENV["TEST_DATABASE_URL"].present? && ENV["DATABASE_URL"].blank? && config[:hostaddr].blank? &&
      config[:service].blank? && (local || neon) &&
      (ENV["DEPLOYMENT_ENV"].blank? || ENV["DEPLOYMENT_ENV"] == "test") &&
      flags.all? { |key| ENV[key].nil? || off.include?(ENV[key].strip.downcase) } &&
      (ENV["PORTAL_EMAIL_TRANSPORT"].blank? || ENV["PORTAL_EMAIL_TRANSPORT"] == "capture") &&
      keys.none? { |key| ENV[key].present? } && ActionMailer::Base.delivery_method == :test &&
      (!neon || ENV["CONNECTED_PAYROLL_MODE"] == "paused")

    $stderr.puts "AIRE shadow target #{host}:#{config[:port] || 5432}/#{database}"
    begin
      ActiveRecord::Base.connection_pool.with_connection do |db|
        abort "AIRE shadow database mismatch" unless db.select_value("SELECT current_database()") == database
        abort "AIRE shadow needs a read-only restore" if neon && db.select_value("SHOW default_transaction_read_only") != "on"
      end
    rescue StandardError
      abort "AIRE shadow cannot verify database target"
    end
  end

  desc "Compare a committed semimonth with a finalized AIRE batch without applying or paying"
  task compare: :environment do
    preflight.call
    begin
      company, period = %w[COMPANY_ID PAY_PERIOD_ID].map { |key| Integer(ENV.fetch(key), 10) }
      batch = ENV.fetch("BATCH_ID")
      raise ArgumentError unless company.positive? && period.positive? && batch.present?

      inputs = { "SNAPSHOT" => Hash, "SHIFTS" => Array, "EXCEPTIONS" => Array }.map do |key, type|
        next unless ENV.key?(key)

        value = JSON.parse(File.binread(ENV.fetch(key)), decimal_class: BigDecimal)
        raise ArgumentError unless value.is_a?(type)

        value
      end
      payload, shifts, exceptions = inputs

      report = Timekeeping::AireShadowComparator.new(company: company, pay_period: period, batch_id: batch,
        payload: payload, shifts: shifts, exceptions: exceptions || []).call
    rescue StandardError
      abort "AIRE shadow refused. Check COMPANY_ID, PAY_PERIOD_ID, BATCH_ID, isolated runtime and frozen evidence."
    end
    puts report.json
    $stderr.puts report.markdown
    abort "AIRE shadow has unexplained differences" unless report.ok?
  end

  desc "Rehearse synthetic AIRE edge cases in a rolled-back read-only transaction"
  task rehearse_edge_cases: :environment do
    preflight.call
    begin
      results = Timekeeping::AireShadowComparator::Rehearsal.call
    rescue StandardError
      abort "AIRE shadow rehearsal refused"
    end
    puts JSON.generate(results)
    abort "AIRE shadow rehearsal failed" unless results.values.all?
  end
end
