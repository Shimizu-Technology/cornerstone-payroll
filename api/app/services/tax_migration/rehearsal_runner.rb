# frozen_string_literal: true

module TaxMigration
  # The isolated Oregon rehearsal of the Phase 4 migration (p4.07, #999): a
  # real cornerstone-tax snapshot migrated into a throwaway Payroll database
  # and a rehearsal-only document bucket, end to end, with every step timed:
  #
  # 1. pass_1: the 23-table migration (Runner) with every document copied
  #    and its SHA-256 verified, then parity;
  # 2. pass_2: the same migration again, which must change nothing and
  #    reach the same parity;
  # 3. payroll_backfill: Payroll's native Tax IDs (PayrollCrosswalkBackfill);
  # 4. portal_onboarding_dry_run: the portal invitation campaign as a dry
  #    run (PortalOnboardingCampaign), which only counts;
  # 5. native_readers (verify_native_readers: true): what p4.05's native
  #    readers would read, read only: the native choice feed's counts and how
  #    profitability would match hours to links with native IDs.
  #
  # Before it reads or writes anything (preflight!) it refuses unless:
  # - TAX_REHEARSAL_MODE is isolated_oregon;
  # - portal email is off (PORTAL_EMAIL_NOTIFICATIONS_ENABLED), so no client
  #   can get an email;
  # - TAX_DATABASE_REGION is aws-us-west-2;
  # - every Tax document bucket it writes (TAX_DOCUMENTS_BUCKET and any
  #   TAX_QUARANTINE_BUCKET) names a rehearsal bucket, isn't the legacy
  #   bucket (LEGACY_TAX_S3_BUCKET), and isn't a production or shared one;
  # - the snapshot (LEGACY_TAX_DATABASE_URL) isn't Payroll's own database
  #   (same host, port and database name).
  # run! then also refuses a demo or inactive organization and an isolated
  # Tax runtime that doesn't verify. Each step refuses what it always does.
  #
  # The Report holds counts, booleans, SHA-256 tallies and timings only:
  # never a name, email, tax ID, bank number or setting value. A step that
  # fails with a TaxMigration::Error (whose messages carry no taxpayer value)
  # is reported and stops the steps after it.
  #
  #   TaxMigration::RehearsalRunner.new(organization:, operator:, source:, objects:, bank_decryptor:).run!
  class RehearsalRunner
    MODE = "isolated_oregon"
    REGION = "aws-us-west-2"
    BUCKET_MARKER = "rehearsal"
    PRODUCTION_BUCKETS = %w[
      cornerstone-tax-documents-prod-usw2 cornerstone-tax-backups-prod-usw2 cornerstone-tax-upload-scan-prod-usw2
    ].freeze
    # Payroll's and the Tax backup and scan buckets, wherever this runs.
    SHARED_BUCKET_ENV = %w[R2_BUCKET_NAME R2_BUCKET BACKUP_S3_BUCKET TAX_BACKUP_S3_BUCKET UPLOAD_SCAN_BUCKET].freeze
    TARGET_BUCKET_ENV = %w[TAX_DOCUMENTS_BUCKET TAX_QUARANTINE_BUCKET].freeze
    TRUTHY = %w[true 1 yes].freeze
    LOCAL_HOSTS = %w[localhost 127.0.0.1 ::1].freeze
    STEPS = %w[pass_1 pass_2 payroll_backfill portal_onboarding_dry_run].freeze
    REASON = "Read native Tax Practice links for the p4.07 rehearsal"

    Report = Data.define(:organization_id, :steps, :expected, :timings) do
      def ok?
        expected.all? { |step| steps.dig(step, "ok") == true }
      end

      def to_h
        { "mode" => MODE, "organization_id" => organization_id, "ok" => ok?, "steps" => steps,
          "timings_ms" => timings.merge("total" => timings.values.sum) }
      end
    end

    # Refuses (TaxMigration::Refused) unless env describes an isolated Oregon
    # rehearsal. Reads settings only; connects to nothing.
    def self.preflight!(env = ENV, database_config: ActiveRecord::Base.connection_db_config.configuration_hash)
      raise Refused, "TAX_REHEARSAL_MODE must be #{MODE}" unless env["TAX_REHEARSAL_MODE"].to_s.strip == MODE
      if TRUTHY.include?(env["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"].to_s.strip.downcase)
        raise Refused, "Turn PORTAL_EMAIL_NOTIFICATIONS_ENABLED off: a rehearsal never sends email"
      end
      raise Refused, "TAX_DATABASE_REGION must be #{REGION}" unless env["TAX_DATABASE_REGION"].to_s.strip == REGION

      check_buckets!(env)
      check_databases!(env, database_config)
      failure = TaxDocumentStorage.configuration_failure(env: env)
      raise Refused, "Tax document storage refused: #{failure}" if failure
    end

    def self.check_buckets!(env)
      legacy = bucket(env["LEGACY_TAX_S3_BUCKET"])
      raise Refused, "LEGACY_TAX_S3_BUCKET is required" if legacy.empty?
      raise Refused, "TAX_DOCUMENTS_BUCKET is required" if bucket(env["TAX_DOCUMENTS_BUCKET"]).empty?

      shared = PRODUCTION_BUCKETS + SHARED_BUCKET_ENV.map { |name| bucket(env[name]) }.compact_blank
      TARGET_BUCKET_ENV.each do |name|
        target = bucket(env[name])
        next if target.empty?
        raise Refused, "#{name} must not be the legacy bucket" if target == legacy
        raise Refused, "#{name} must name a #{BUCKET_MARKER} bucket" unless target.include?(BUCKET_MARKER)
        raise Refused, "#{name} must not be a production or shared bucket" if shared.include?(target)
      end
    end

    # The snapshot must be another database than Payroll's: compared by
    # host, port and name, with every local host the same host.
    def self.check_databases!(env, database_config)
      legacy = env["LEGACY_TAX_DATABASE_URL"].to_s.strip
      raise Refused, "LEGACY_TAX_DATABASE_URL is required" if legacy.empty?

      source = database_identity(conninfo(legacy))
      raise Refused, "LEGACY_TAX_DATABASE_URL must name its database" if source.last.empty?

      config = database_config.to_h.symbolize_keys
      targets = [ { host: config[:host], port: config[:port], dbname: config[:database] } ]
      targets += [ config[:url], env["DATABASE_URL"] ].compact_blank.map { |url| conninfo(url) }
      targets = targets.map { |target| database_identity(target) }
      raise Refused, "LEGACY_TAX_DATABASE_URL must not be Payroll's own database" if targets.include?(source)
    end

    def self.conninfo(url)
      PG::Connection.conninfo_parse(url.to_s).to_h { |option| [ option[:keyword].to_sym, option[:val] ] }
    rescue PG::Error
      raise Refused, "A database URL couldn't be read", cause: nil
    end

    def self.database_identity(options)
      host = (options[:host].presence || options[:hostaddr]).to_s.split(",").first.to_s.strip.downcase
      host = "local" if host.empty? || host.start_with?("/") || LOCAL_HOSTS.include?(host)
      port = options[:port].to_s.split(",").first.to_s.strip
      [ host, Integer(port.presence || 5432, exception: false), options[:dbname].to_s.strip.downcase ]
    end

    def self.bucket(name)
      name.to_s.strip.downcase
    end
    private_class_method :check_buckets!, :check_databases!, :conninfo, :database_identity, :bucket

    def initialize(organization:, operator:, source:, objects:, bank_decryptor:, storage: nil, verify_native_readers: false,
                   env: ENV)
      @organization = organization
      @operator = operator
      @source = source
      @objects = objects
      @bank_decryptor = bank_decryptor
      @storage = storage
      @verify_native_readers = verify_native_readers == true
      @env = env
    end

    def run!
      self.class.preflight!(@env)
      refuse_unless_ready!
      storage = @storage || TaxDocumentStorage.new
      @steps = {}
      @timings = {}
      first = step("pass_1") { migrate(storage).then { |report| [ migration(report), report ] } }
      step("pass_2") { migrate(storage).then { |report| [ migration(report, first: first), report ] } }
      step("payroll_backfill") { backfill }
      step("portal_onboarding_dry_run") { portal_dry_run }
      step("native_readers") { native_readers } if @verify_native_readers

      expected = STEPS + (@verify_native_readers ? %w[native_readers] : [])
      report = Report.new(organization_id: @organization.id, steps: @steps, expected: expected, timings: @timings)
      PayrollTelemetry.log(:info, "tax_migration_rehearsal", organization_id: @organization.id, ok: report.ok?,
        timings_ms: report.to_h["timings_ms"])
      report
    end

    private

    def refuse_unless_ready!
      unless @organization.is_a?(Organization) && @organization.persisted?
        raise Refused, "The rehearsal needs a saved destination organization"
      end

      @organization.reload
      raise Refused, "The rehearsal refuses a demo organization" if @organization.demo?
      raise Refused, "The rehearsal needs an active destination organization" unless @organization.active?

      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
      raise Refused, "The rehearsal refused: #{error.message}", cause: nil
    end

    # Runs one timed step; the block answers [counts, value] or counts, and
    # step answers the value. A TaxMigration::Error is reported by class
    # and message, and no step after it runs.
    def step(name)
      return if @halted

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
      counts, value = yield
      @steps[name] = counts
      value
    rescue Error => error
      @halted = true
      @steps[name] = { "ok" => false, "error" => error.class.name, "message" => error.message }
      nil
    ensure
      @timings[name] = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started if started
    end

    def migrate(storage)
      Runner.new(organization: @organization, operator: @operator, source: @source, objects: @objects,
        bank_decryptor: @bank_decryptor, storage: storage, enqueue_scans: false).run!
    end

    # A second pass is idempotent when it created and updated nothing, left
    # out the same rows, made the same adjustments and reached the same
    # parity.
    def migration(report, first: nil)
      counts = report.to_h.except("organization_id")
      return counts unless first

      idempotent = report.stats.values.all? { |outcome| outcome["created"].zero? && outcome["updated"].zero? } &&
        report.stats.transform_values { |outcome| outcome["skipped"] } == first.stats.transform_values { |outcome| outcome["skipped"] } &&
        report.adjustments == first.adjustments && report.parity.to_h == first.parity.to_h
      counts.merge("ok" => report.ok? && idempotent, "idempotent" => idempotent)
    end

    def backfill
      PayrollCrosswalkBackfill.new(organization: @organization, operator: @operator).run!.to_h.except("organization_id")
    end

    # Counts only: the preview's link and client IDs stay out of the report.
    def portal_dry_run
      report = PortalOnboardingCampaign.new(organization: @organization, actor: @operator, dry_run: true).run!
      { "ok" => report.dry_run == true, "dry_run" => report.dry_run, "counts" => report.counts }
    end

    # What p4.05's readers would read, without turning the master switch on
    # or writing a row: the native choice feed's counts, and how many hour
    # rows would match a different client or staff link (or lose theirs) if
    # profitability matched by native IDs.
    def native_readers
      feed = Timekeeping::PracticeChoices::NativeFeed.new(organization: @organization, actor: @operator).fetch
      lists = %w[clients categories tasks].index_with do |list|
        feed.fetch(list).each_with_object(Hash.new(0)) do |item, counts|
          counts[item.key?("status") ? item["status"] : (item["is_active"] ? "active" : "inactive")] += 1
        end.sort.to_h
      end
      routing = TenantScope.as_system(reason: REASON) { link_routing }
      lost = routing.values_at("client_rows_unmatched", "staff_rows_unmatched").sum
      { "ok" => lost.zero?, "master_enabled" => TaxPracticeNativeMaster.enabled?(@organization), "feed" => lists,
        "work_hour_rows" => routing }
    end

    def link_routing
      client_links = WorkHourClientLink.active.where(organization_id: @organization.id).to_a
      staff_links = WorkHourStaffLink.active.where(organization_id: @organization.id).to_a
      legacy = ClientProfitability::LinkResolver.new(client_links: client_links, staff_links: staff_links, native: false)
      native = ClientProfitability::LinkResolver.new(client_links: client_links, staff_links: staff_links, native: true)
      counts = %w[total client_rows_rerouted client_rows_unmatched staff_rows_rerouted staff_rows_unmatched].index_with { 0 }
      WorkHourRow.where(organization_id: @organization.id)
        .pluck(:tax_client_id, :native_tax_client_id, :tax_user_id, :native_user_id).each do |client, native_client, user, native_user|
        counts["total"] += 1
        tally(counts, "client", legacy.client_link(client, native_client), native.client_link(client, native_client))
        tally(counts, "staff", legacy.staff_link(user, native_user), native.staff_link(user, native_user))
      end
      counts
    end

    def tally(counts, kind, legacy, native)
      return if legacy&.id == native&.id

      counts[native.nil? ? "#{kind}_rows_unmatched" : "#{kind}_rows_rerouted"] += 1
    end
  end
end
