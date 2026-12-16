# frozen_string_literal: true

require "aws-sdk-s3"
require "json"

namespace :operations do
  namespace :tax_migration do
    # The isolated Oregon rehearsal of the Phase 4 migration (p4.07, #999):
    # TaxMigration::RehearsalRunner over a read-only cornerstone-tax snapshot
    # (TaxMigration::PostgresSource) and its GET/HEAD-only legacy bucket.
    # Run it only in the throwaway rehearsal deployment, never production.
    #
    # Run it under DEPLOYMENT_ENV=rehearsal (RehearsalDeployment), which
    # boots the production build with nothing but S3 for the rehearsal and
    # legacy buckets reachable.
    #
    # Required ENV:
    #   TAX_REHEARSAL_MODE=isolated_oregon, TAX_DATABASE_REGION=aws-us-west-2,
    #   TAX_STORAGE_REGION=us-west-2, PORTAL_EMAIL_NOTIFICATIONS_ENABLED off,
    #   TAX_DOCUMENTS_BUCKET (a rehearsal bucket), ORGANIZATION_ID,
    #   OPERATOR_USER_ID, LEGACY_TAX_DATABASE_URL (a direct endpoint, not a
    #   pooler), LEGACY_TAX_S3_BUCKET, LEGACY_TAX_S3_REGION (any region),
    #   LEGACY_TAX_S3_ACCESS_KEY_ID, LEGACY_TAX_S3_SECRET_ACCESS_KEY (read-only
    #   credentials), LEGACY_TAX_ENCRYPTION_PRIMARY_KEY (comma-separated when
    #   the legacy app rotated keys), LEGACY_TAX_ENCRYPTION_SALT.
    # Optional: TAX_REHEARSAL_VERIFY_NATIVE_READERS=true adds the p4.05
    # native reader check.
    #
    # Every setting, the organization, the operator and the isolated runtime
    # are checked before the snapshot or the legacy bucket is opened. Logs go
    # to stderr, so stdout holds only the report's JSON (counts, booleans and
    # timings). Exits non-zero unless every step passed; a refusal or failure
    # prints only its error class and a plain-words reason, never a value,
    # URL or credential.
    desc "Rehearse the cornerstone-tax migration in the isolated Oregon rehearsal (p4.07); prints counts-only JSON"
    task rehearse: :environment do
      required = %w[
        ORGANIZATION_ID OPERATOR_USER_ID LEGACY_TAX_DATABASE_URL LEGACY_TAX_S3_BUCKET LEGACY_TAX_S3_REGION
        LEGACY_TAX_S3_ACCESS_KEY_ID LEGACY_TAX_S3_SECRET_ACCESS_KEY LEGACY_TAX_ENCRYPTION_PRIMARY_KEY LEGACY_TAX_ENCRYPTION_SALT
      ]
      loggers = [ Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger ]
      stderr = ActiveSupport::Logger.new($stderr, level: Rails.logger&.level || :info)
      Rails.logger = ActiveRecord::Base.logger = ActiveJob::Base.logger = stderr
      begin
        TaxMigration::RehearsalRunner.preflight!(ENV)
        missing = required.reject { |name| ENV[name].to_s.strip.present? }
        abort "Tax migration rehearsal needs #{missing.join(', ')}" if missing.any?

        organization = Organization.find_by(id: Integer(ENV.fetch("ORGANIZATION_ID"), exception: false))
        operator = User.find_by(id: Integer(ENV.fetch("OPERATOR_USER_ID"), exception: false))
        abort "Tax migration rehearsal needs an existing ORGANIZATION_ID" unless organization
        abort "Tax migration rehearsal needs an existing OPERATOR_USER_ID" unless operator

        TaxMigration::RehearsalRunner.ready!(organization: organization, operator: operator, env: ENV)
        client = Aws::S3::Client.new(region: ENV.fetch("LEGACY_TAX_S3_REGION"),
          credentials: Aws::Credentials.new(ENV.fetch("LEGACY_TAX_S3_ACCESS_KEY_ID"), ENV.fetch("LEGACY_TAX_S3_SECRET_ACCESS_KEY")))
        objects = TaxMigration::S3ObjectSource.new(bucket: ENV.fetch("LEGACY_TAX_S3_BUCKET"), client: client)
        decryptor = TaxMigration::LegacyBankDecryptor.new(primary_keys: ENV.fetch("LEGACY_TAX_ENCRYPTION_PRIMARY_KEY").split(","),
          key_derivation_salt: ENV.fetch("LEGACY_TAX_ENCRYPTION_SALT"))
        verify_native_readers = TaxMigration::RehearsalRunner::TRUTHY
          .include?(ENV["TAX_REHEARSAL_VERIFY_NATIVE_READERS"].to_s.strip.downcase)

        report = TaxMigration::PostgresSource.open(ENV.fetch("LEGACY_TAX_DATABASE_URL")) do |source|
          TaxMigration::RehearsalRunner.new(organization: organization, operator: operator, source: source, objects: objects,
            bank_decryptor: decryptor, storage: TaxDocumentStorage.new(env: ENV), verify_native_readers: verify_native_readers,
            env: ENV).run!
        end
      rescue TaxMigration::Error => error
        abort "Tax migration rehearsal refused (#{error.class.name}): #{TaxMigration::RehearsalRunner.safe_message(error)}"
      rescue StandardError => error
        abort "Tax migration rehearsal failed (#{error.class.name})"
      ensure
        Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger = loggers
      end

      puts JSON.pretty_generate(report.to_h)
      abort "Tax migration rehearsal failed: see the report above." unless report.ok?
    end

    # Turns Phone clock on for the organization's practice company in the
    # isolated Oregon rehearsal, which has no live Clerk session to verify a
    # second factor with. ModuleSwitch.turn_on_for_rehearsal! does it only for
    # that company, only while RehearsalDeployment.rehearsal_time_history_allowed?
    # holds, and keeps the plan, wording approval and single-clock gates. Production
    # and every other company keep the second factor. Run it before
    # rehearse_time_history.
    #
    # Required ENV: what rehearse_time_history reads (PRODUCTION_DATABASE_HOSTS,
    # ORGANIZATION_ID, OPERATOR_USER_ID). Prints a counts-only JSON line.
    desc "Turn Phone clock on for the practice company in the isolated Oregon rehearsal (p4.07)"
    task enable_rehearsal_phone_clock: :environment do
      loggers = [ Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger ]
      stderr = ActiveSupport::Logger.new($stderr, level: Rails.logger&.level || :info)
      Rails.logger = ActiveRecord::Base.logger = ActiveJob::Base.logger = stderr
      begin
        TaxMigration::RehearsalRunner.preflight!(ENV)
        abort "Rehearsal Phone clock needs PRODUCTION_DATABASE_HOSTS, ORGANIZATION_ID, OPERATOR_USER_ID" if
          %w[PRODUCTION_DATABASE_HOSTS ORGANIZATION_ID OPERATOR_USER_ID].any? { |name| ENV[name].to_s.strip.blank? }
        unless RehearsalDeployment.rehearsal_time_history_allowed?(env: ENV)
          abort "Rehearsal Phone clock refused (TaxMigration::Refused): the rehearsal must run isolated, with PRODUCTION_DATABASE_HOSTS set and no Payroll database on it"
        end

        organization = Organization.find_by(id: Integer(ENV.fetch("ORGANIZATION_ID"), exception: false))
        operator = User.find_by(id: Integer(ENV.fetch("OPERATOR_USER_ID"), exception: false))
        abort "Rehearsal Phone clock needs an existing ORGANIZATION_ID" unless organization
        abort "Rehearsal Phone clock needs an existing OPERATOR_USER_ID" unless operator

        practice = TaxMigration::RehearsalTimeHistoryImport.practice_company!(organization, nil)
        activation = TenantScope.with_company(practice.id) do
          open = CompanyModuleSwitch.where(company_id: practice.id, key: ModuleSwitch::PHONE_CLOCK_KEY).order(id: :desc).first
          if open&.open? && !ModuleSwitch.inert_activation?(practice, open)
            open
          else
            ModuleSwitch.turn_on_for_rehearsal!(practice, actor: operator, expected_id: open&.id)
          end
        end
      rescue TaxMigration::Error, ModuleSwitch::Error => error
        abort "Rehearsal Phone clock refused (#{error.class.name}): #{TaxMigration::RehearsalRunner.safe_message(error)}"
      rescue StandardError => error
        abort "Rehearsal Phone clock failed (#{error.class.name})"
      ensure
        Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger = loggers
      end

      puts JSON.pretty_generate("ok" => true, "company_id" => practice.id, "activation_id" => activation.id)
    end

    # Staff Time History (#841) for the same rehearsal: builds Tax's export
    # in memory from the snapshot and imports it into the organization's
    # practice company (TaxMigration::RehearsalTimeHistoryImport), so the
    # rehearse task's payroll backfill can map Payroll's hours to native
    # entries. Run it before rehearse. Nothing is written to disk and nothing
    # but the snapshot is opened.
    #
    # Required ENV: everything rehearse's preflight reads, plus
    # PRODUCTION_DATABASE_HOSTS (no Payroll database may be on it),
    # ORGANIZATION_ID, OPERATOR_USER_ID (active firm staff who may administer
    # the practice company) and LEGACY_TAX_DATABASE_URL. Optional: COMPANY_ID,
    # which must be the organization's practice company. Phone clock must
    # already be on for that company (enable_rehearsal_phone_clock turns it on) (docs/runbooks/TAX_CUTOVER_WRITE_FENCE_AND_DRAIN.md).
    #
    # Same output rules as rehearse: stdout holds only the report's JSON
    # (counts, ids and timings); a refusal prints only its error class and a
    # plain-words reason.
    desc "Import Tax staff time history in the isolated Oregon rehearsal (p4.07); prints counts-only JSON"
    task rehearse_time_history: :environment do
      required = %w[ORGANIZATION_ID OPERATOR_USER_ID LEGACY_TAX_DATABASE_URL]
      loggers = [ Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger ]
      stderr = ActiveSupport::Logger.new($stderr, level: Rails.logger&.level || :info)
      Rails.logger = ActiveRecord::Base.logger = ActiveJob::Base.logger = stderr
      begin
        TaxMigration::RehearsalRunner.preflight!(ENV)
        missing = required.reject { |name| ENV[name].to_s.strip.present? }
        abort "Staff time history rehearsal needs #{missing.join(', ')}" if missing.any?

        organization = Organization.find_by(id: Integer(ENV.fetch("ORGANIZATION_ID"), exception: false))
        operator = User.find_by(id: Integer(ENV.fetch("OPERATOR_USER_ID"), exception: false))
        abort "Staff time history rehearsal needs an existing ORGANIZATION_ID" unless organization
        abort "Staff time history rehearsal needs an existing OPERATOR_USER_ID" unless operator
        company = nil
        if ENV["COMPANY_ID"].to_s.strip.present?
          company_id = Integer(ENV.fetch("COMPANY_ID").strip, exception: false)
          company = company_id && TenantScope.as_system(reason: TaxMigration::RehearsalTimeHistoryImport::REASON) do
            Company.find_by(id: company_id, organization_id: organization.id)
          end
          abort "Staff time history rehearsal needs COMPANY_ID to be a company in ORGANIZATION_ID" unless company
        end

        TaxMigration::RehearsalTimeHistoryImport.ready!(organization: organization, operator: operator, company: company, env: ENV)
        report = TaxMigration::PostgresSource.open(ENV.fetch("LEGACY_TAX_DATABASE_URL")) do |source|
          TaxMigration::RehearsalTimeHistoryImport.new(organization: organization, operator: operator, source: source,
            company: company, env: ENV).run!
        end
      rescue TaxMigration::Error => error
        abort "Staff time history rehearsal refused (#{error.class.name}): #{TaxMigration::RehearsalRunner.safe_message(error)}"
      rescue StandardError => error
        abort "Staff time history rehearsal failed (#{error.class.name})"
      ensure
        Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger = loggers
      end

      puts JSON.pretty_generate(report.to_h)
      abort "Staff time history rehearsal failed: see the report above." unless report.ok?
    end
  end
end
