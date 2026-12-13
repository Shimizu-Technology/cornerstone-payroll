# frozen_string_literal: true

module TaxMigration
  # The isolated Oregon rehearsal of the Phase 4 migration (p4.07, #999): a
  # real cornerstone-tax snapshot migrated into a throwaway Payroll database
  # and a rehearsal-only document bucket, end to end, with every step timed:
  #
  # 0. enum_audit: every legacy enum value the migration can't map
  #    (EnumAudit), counted by table.column; any at all stops the rehearsal
  #    before pass 1 writes a row;
  # 1. pass_1: the 23-table migration (Runner) with every document copied
  #    and its SHA-256 verified, then parity;
  # 2. pass_2: the same migration again, which must create and update
  #    nothing and reach the same parity;
  # 3. payroll_backfill: Payroll's native Tax IDs (PayrollCrosswalkBackfill);
  # 4. portal_onboarding_dry_run: the portal invitation campaign as a dry
  #    run (PortalOnboardingCampaign), which only counts;
  # 5. native_readers (verify_native_readers: true): what p4.05's native
  #    readers would read: the native choice feed's counts and how
  #    profitability would match hours to links with native IDs. It changes
  #    no business row and never turns the master switch on; the feed's read
  #    is audited, so it appends one Tax system scope audit entry.
  #
  # Before it connects to the snapshot or the legacy bucket (preflight!) it
  # refuses unless DEPLOYMENT_ENV is rehearsal and:
  # - TAX_REHEARSAL_MODE is isolated_oregon;
  # - portal email is off (PORTAL_EMAIL_NOTIFICATIONS_ENABLED);
  # - TAX_DATABASE_REGION is aws-us-west-2 and TAX_STORAGE_REGION us-west-2
  #   (LEGACY_TAX_S3_REGION may be any region);
  # - every Tax document bucket it writes names a rehearsal bucket, isn't the
  #   legacy bucket and isn't a production or shared one, and neither the
  #   legacy bucket nor the snapshot's host is a production one
  #   (RehearsalDeployment);
  # - the snapshot (LEGACY_TAX_DATABASE_URL) is a direct, unpooled endpoint
  #   (PostgresSource's read-only settings are per session) and isn't any of
  #   Payroll's databases, a Neon pooled host matching its direct host.
  # ready! adds the destination: an active, non-demo organization, an
  # operator who is active firm staff (PayrollCrosswalkBackfill's roles)
  # with an active Tax admin grant, the client portal switch on, the RLS
  # context guard on and a verified isolated Tax runtime.
  #
  # The Report holds counts, booleans, SHA-256 tallies and timings only:
  # never a name, email, tax ID, bank number or setting value. A step that
  # fails, by raising a TaxMigration::Error or by answering ok: false, is
  # reported and no step after it runs.
  #
  #   TaxMigration::RehearsalRunner.new(organization:, operator:, source:, objects:, bank_decryptor:).run!
  class RehearsalRunner
    MODE = RehearsalDeployment::MODE
    TRUTHY = RehearsalDeployment::TRUTHY
    LOCAL_HOSTS = %w[localhost 127.0.0.1 ::1].freeze
    STEPS = %w[enum_audit pass_1 pass_2 payroll_backfill portal_onboarding_dry_run].freeze
    REASON = "Read native Tax Practice links for the p4.07 rehearsal"
    # Adjustments a run records only when it creates the row, so a second
    # pass never repeats them.
    CREATION_ONLY_ADJUSTMENTS = %w[workflow_stage_slug_disambiguated].freeze
    # A message reported as is: plain words, no address, no URL, and no long
    # or formatted number (an SSN, EIN, phone, routing or account number,
    # with or without separators).
    SAFE_MESSAGE = %r{\A[A-Za-z0-9 _.,:;()'/=-]{1,240}\z}
    UNSAFE_MESSAGE = %r{://|\d(?:[\s.()/-]*\d){5,}}
    WITHHELD = "message withheld"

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
      raise Refused, "DEPLOYMENT_ENV must be rehearsal" unless RehearsalDeployment.rehearsal?(env)

      failure = RehearsalDeployment.setting_failure(env)
      raise Refused, failure if failure

      check_databases!(env, database_config)
      failure = TaxDocumentStorage.configuration_failure(env: env)
      raise Refused, "Tax document storage refused: #{failure}" if failure
    end

    # preflight! and every destination check, before the snapshot or the
    # legacy bucket is opened.
    def self.ready!(organization:, operator:, env: ENV)
      preflight!(env)
      unless organization.is_a?(Organization) && organization.persisted?
        raise Refused, "The rehearsal needs a saved destination organization"
      end

      organization.reload
      raise Refused, "The rehearsal refuses a demo organization" if organization.demo?
      raise Refused, "The rehearsal needs an active destination organization" unless organization.active?
      raise Refused, "The rehearsal needs a saved operator user" unless operator.is_a?(User) && operator.persisted?

      operator.reload
      unless operator.active? && PayrollCrosswalkBackfill::OPERATOR_ROLES.include?(operator.role)
        raise Refused, "The rehearsal needs an active firm staff operator"
      end
      unless TaxStaffAccessGrant.lookup_active(user_id: operator.id, organization_id: organization.id)&.admin?
        raise Refused, "The rehearsal needs an operator with an active Tax admin grant in this organization"
      end
      raise Refused, "Turn on org.tax_practice.client_portal first" unless PortalOnboardingCampaign.client_portal_on?(organization)
      raise Refused, "The rehearsal needs the RLS context guard on" unless RlsContextGuard.enabled?

      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
      raise Refused, "The rehearsal refused: #{error.message}", cause: nil
    end

    # error's message when it is plain words, otherwise WITHHELD.
    def self.safe_message(error)
      message = error.message.to_s
      message.match?(SAFE_MESSAGE) && !message.match?(UNSAFE_MESSAGE) ? message : WITHHELD
    end

    # The snapshot must be a direct endpoint and another database than any
    # of Payroll's: compared by host, port and name, with every local host
    # one host and a Neon pooled host its direct host.
    def self.check_databases!(env, database_config)
      legacy = env["LEGACY_TAX_DATABASE_URL"].to_s.strip
      raise Refused, "LEGACY_TAX_DATABASE_URL is required" if legacy.empty?

      options = conninfo(legacy)
      host = (options[:host].presence || options[:hostaddr]).to_s
      if host.match?(RlsConfiguration::POOLED_HOST) || options[:port].to_s.split(",").include?(RlsConfiguration::POOLED_PORT.to_s)
        raise Refused, "LEGACY_TAX_DATABASE_URL must be a direct (unpooled) endpoint: the snapshot session is read-only per session"
      end
      source = database_identity(options)
      raise Refused, "LEGACY_TAX_DATABASE_URL must name its database" if source.last.empty?

      configs = [ database_config ] + ActiveRecord::Base.configurations.configs_for(env_name: Rails.env).map(&:configuration_hash)
      targets = configs.map { |config| config.to_h.symbolize_keys }.flat_map do |config|
        [ { host: config[:host], port: config[:port], dbname: config[:database] }, config[:url].presence && conninfo(config[:url]) ]
      end
      targets += RehearsalDeployment::DATABASE_SETTINGS.filter_map { |name| env[name].presence && conninfo(env[name]) }
      if targets.compact.map { |target| database_identity(target) }.include?(source)
        raise Refused, "LEGACY_TAX_DATABASE_URL must not be Payroll's own database"
      end
    end

    def self.conninfo(url)
      PG::Connection.conninfo_parse(url.to_s).to_h { |option| [ option[:keyword].to_sym, option[:val] ] }
    rescue PG::Error
      raise Refused, "A database URL couldn't be read", cause: nil
    end

    def self.database_identity(options)
      host = StagingDatabasePolicy.endpoint_host((options[:host].presence || options[:hostaddr]).to_s.split(",").first.to_s.strip)
      host = "local" if host.empty? || host.start_with?("/") || LOCAL_HOSTS.include?(host)
      port = options[:port].to_s.split(",").first.to_s.strip
      [ host, Integer(port.presence || 5432, exception: false), options[:dbname].to_s.strip.downcase ]
    end
    private_class_method :check_databases!, :conninfo, :database_identity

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
      self.class.ready!(organization: @organization, operator: @operator, env: @env)
      storage = @storage || TaxDocumentStorage.new(env: @env)
      @steps = {}
      @timings = {}
      @halted = false
      step("enum_audit") { EnumAudit.new(source: @source).call.to_h }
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

    # Runs one timed step; the block answers [counts, value] or counts, and
    # step answers the value. A step that raises a TaxMigration::Error is
    # reported by class and safe message; one whose counts aren't ok stays
    # as reported. Either way no step after it runs.
    def step(name)
      return if @halted

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
      counts, value = yield
      @steps[name] = counts
      @halted = true unless counts["ok"] == true
      value
    rescue Error => error
      @halted = true
      @steps[name] = { "ok" => false, "error_class" => error.class.name, "message" => self.class.safe_message(error) }
      nil
    ensure
      @timings[name] = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started if started
    end

    def migrate(storage)
      Runner.new(organization: @organization, operator: @operator, source: @source, objects: @objects,
        bank_decryptor: @bank_decryptor, storage: storage, enqueue_scans: false).run!
    end

    # A second pass is idempotent when it created and updated nothing, left
    # out the same rows, made the same adjustments (bar those only a
    # creation makes) and reached the same parity.
    def migration(report, first: nil)
      counts = report.to_h.except("organization_id")
      return counts unless first

      idempotent = report.stats.values.all? { |outcome| outcome["created"].zero? && outcome["updated"].zero? } &&
        report.stats.transform_values { |outcome| outcome["skipped"] } == first.stats.transform_values { |outcome| outcome["skipped"] } &&
        report.adjustments.except(*CREATION_ONLY_ADJUSTMENTS) == first.adjustments.except(*CREATION_ONLY_ADJUSTMENTS) &&
        report.parity.to_h == first.parity.to_h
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
    # or changing a business row: the native choice feed's counts (an audited
    # read: NativeFeed's Tax system scope appends its audit entry), and how
    # many hour rows would match a different client or staff link (or lose
    # theirs) if profitability matched by native IDs.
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
