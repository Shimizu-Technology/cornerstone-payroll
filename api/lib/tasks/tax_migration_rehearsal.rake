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
  end
end
