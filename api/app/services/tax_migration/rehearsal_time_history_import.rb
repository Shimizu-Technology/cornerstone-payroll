# frozen_string_literal: true

require "bigdecimal"

module TaxMigration
  # Staff Time History (#841) for the isolated Oregon rehearsal (p4.07,
  # #999): the export cornerstone-tax's Payroll::StaffTimeHistoryExporter
  # writes, built in memory from a read-only snapshot (a TaxMigration::Source),
  # then imported into the organization's practice company with
  # Timekeeping::StaffTimeHistory::Importer, chunk by chunk, as Payroll's
  # Tax time history page would. PayrollCrosswalkBackfill (RehearsalRunner's
  # payroll_backfill step) then maps work_hour_rows.entry_ids to the native
  # entries this records.
  #
  # The manifest and chunks match the exporter's (Tax's
  # docs/PAYROLL_STAFF_TIME_HISTORY_EXPORT.md) value for value, so their
  # checksums are the ones Tax would send: every entry in the range with its
  # work lines (time_entry_allocations), the newest correction reason from its
  # audit log, the saved report exports overlapping the range, and the tax
  # return and operation task it is linked to, normalized as Tax's
  # CanonicalJson normalizes them. Nothing is written to disk and nothing
  # leaves the process.
  #
  # ready! refuses before the snapshot is opened unless RehearsalRunner's
  # preflight! passes and the rehearsal is isolated with no Payroll database
  # on PRODUCTION_DATABASE_HOSTS (RehearsalDeployment.rehearsal_time_history_allowed?);
  # and unless the organization is active and not a demo, its practice company
  # is live with Phone clock on, the operator is active firm staff who may
  # administer that company (as Payroll's Tax time history page requires),
  # the RLS context guard is on and the isolated Tax runtime verifies.
  #
  # The Report holds counts, ids and timings only: never a name, email,
  # label or correction reason.
  #
  #   TaxMigration::RehearsalTimeHistoryImport.new(organization:, operator:, source:).run!
  class RehearsalTimeHistoryImport
    MODE = RehearsalDeployment::MODE
    REASON = "Import Tax staff time history for the p4.07 rehearsal"
    ACTION = "tax_migration_rehearsal_time_history"
    SCHEMA_VERSION = "1.0"
    SOURCE = Timekeeping::StaffTimeHistory::SOURCE
    SWITCH_KEY = Timekeeping::StaffTimeHistory::SWITCH_KEY
    LIMITS = { entries: 2_000, exports: 500, practice_references: 2_000 }.freeze
    MAX_CHUNKS = 10_000
    # Tax's TimeClockService::BUSINESS_TIMEZONE.
    BUSINESS_TIMEZONE = "Guam"
    APPROVAL_STATES = %w[approved pending denied none].freeze
    # The snapshot tables the export reads (or Tax's timekeeping schema
    # holds): each must exist, though it may be empty.
    REQUIRED_TABLES = %w[
      time_entries time_entry_allocations time_entry_breaks time_categories report_exports users audit_logs clients
      tax_returns operation_tasks
    ].freeze
    CORRECTION_MARKER = "; correction reason: "
    MAX_SAFE_INTEGER = (2**53) - 1

    Report = Data.define(:organization_id, :company_id, :import_id, :status, :chunk_count, :chunks_applied,
                         :expected, :imported, :reconciliation, :timings) do
      def ok?
        status == "completed"
      end

      def to_h
        { "mode" => MODE, "organization_id" => organization_id, "company_id" => company_id, "import_id" => import_id, "ok" => ok?,
          "status" => status, "chunk_count" => chunk_count, "chunks_applied" => chunks_applied,
          "entries_exported" => expected["entries"], "exported" => counts_only(expected), "imported" => counts_only(imported),
          "reconciliation" => reconciliation, "timings_ms" => timings.merge("total" => timings.values.sum) }
      end

      private

      # The snapshot decides the review state names, so only Tax's own states
      # are reported by name; anything else is counted as "unknown".
      def counts_only(counts)
        counts.to_h.merge("by_approval_status" => counts.to_h.fetch("by_approval_status", {}).to_h.each_with_object({}) do |(state, number), states|
          key = APPROVAL_STATES.include?(state) ? state : "unknown"
          states[key] = states.fetch(key, 0) + number.to_i
        end)
      end
    end

    # RehearsalRunner.preflight! and every destination check, before the
    # snapshot is opened. Answers the practice company; company, when given,
    # must be it.
    def self.ready!(organization:, operator:, company: nil, env: ENV)
      RehearsalRunner.preflight!(env)
      unless RehearsalDeployment.rehearsal_time_history_allowed?(env: env)
        raise Refused, "Staff time history needs PRODUCTION_DATABASE_HOSTS set and a Payroll database that isn't on it"
      end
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

      practice = practice_company!(organization, company)
      TenantScope.with_company(practice.id) do
        raise Refused, "The operator can't administer the practice company" unless operator_access?(operator, practice)
        raise Refused, "Turn on Phone clock for the practice company first" unless ModuleSwitch.on?(practice, SWITCH_KEY)
      end
      raise Refused, "The rehearsal needs the RLS context guard on" unless RlsContextGuard.enabled?

      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
      practice
    rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
      raise Refused, "The rehearsal refused: #{error.message}", cause: nil
    end

    # The organization's practice company, which must be live, active and operating.
    # Also read by operations:tax_migration:enable_rehearsal_phone_clock.
    def self.practice_company!(organization, company)
      practice = TenantScope.as_system(reason: REASON) do
        ClientProfitabilitySetting.find_by(organization_id: organization.id)&.effective_practice_company
      end
      raise Refused, "The organization has no live practice company" unless practice
      raise Refused, "COMPANY_ID must be the organization's practice company" if company && company.id != practice.id
      unless practice.active? && practice.operating? && !practice.practice_copy?
        raise Refused, "The practice company must be active and operating"
      end

      practice
    end

    # Payroll's Tax time history page's access: staff who may administer the
    # client, with payroll access to it.
    def self.operator_access?(operator, company)
      StaffRolePolicy.allowed?(operator, :staff_workspace) &&
        StaffRolePolicy.allowed?(operator, :manage_client_administration, company: company) &&
        operator.payroll_access_allowed?(deactivate_closed_practice: false) && operator.can_access_company?(company.id)
    end

    def initialize(organization:, operator:, source:, company: nil, generated_at: nil, limits: {}, env: ENV)
      @organization = organization
      @operator = operator
      @source = source
      @company = company
      @generated_at = generated_at
      @limits = LIMITS.merge(limits.to_h.symbolize_keys.slice(*LIMITS.keys))
      @env = env
    end

    def run!
      company = self.class.ready!(organization: @organization, operator: @operator, company: @company, env: @env)
      timings = {}
      export = timed(timings, "export") { build }
      import, applied = timed(timings, "import") { import!(company, export) }
      report = Report.new(organization_id: @organization.id, company_id: company.id, import_id: import.id, status: import.status,
        chunk_count: import.chunk_count, chunks_applied: applied, expected: export.dig("manifest", "expected"),
        imported: import.counts, reconciliation: import.reconciliation, timings: timings)
      PayrollTelemetry.log(:info, ACTION, organization_id: @organization.id, company_id: company.id, ok: report.ok?,
        timings_ms: report.to_h["timings_ms"])
      report
    end

    # { "manifest" => {...}, "chunks" => [...] }, as the exporter answers it.
    # Without generated_at it is stamped with the snapshot's newest change,
    # so the same snapshot always gives the same export (and export id), and
    # a run that stopped part way resumes the import it started.
    def build
      require_tables!
      entries = rows("time_entries")
      generated_at = @generated_at || snapshot_as_of
      range = resolve_range(entries, generated_at)
      entries = entries.select { |entry| range.cover?(date(entry["work_date"])) }
      entry_ids = entries.to_set { |entry| entry["id"] }
      lines = rows("time_entry_allocations").select { |line| entry_ids.include?(line["time_entry_id"]) }
        .sort_by { |line| [ line["position"] || 0, line["id"] ] }.group_by { |line| line["time_entry_id"] }
      corrections = corrections_for(entry_ids)

      entry_rows = entries.map { |entry| normalize(entry_row(entry, lines.fetch(entry["id"], []), corrections[entry["id"]])) }
      export_rows = rows("report_exports").select { |export| date(export["start_date"]) <= range.end && date(export["end_date"]) >= range.begin }
        .map { |export| normalize(export_row(export)) }
      reference_rows = references_for(entries, entry_ids).map { |row| normalize(row) }

      slices = chunk_slices(entry_rows, export_rows, reference_rows)
      export_id = default_export_id(range, generated_at, slices)
      chunks = slices.each_with_index.map { |slice, index| { "export_id" => export_id, "index" => index }.merge(slice) }
      manifest = {
        "schema_version" => SCHEMA_VERSION,
        "source" => SOURCE,
        "export_id" => export_id,
        "generated_at" => timestamp(generated_at),
        "range" => { "start" => range.begin.iso8601, "end" => range.end.iso8601 },
        "chunk_count" => chunks.length,
        "chunk_checksums" => chunks.map { |chunk| Timekeeping::StaffTimeHistory.checksum(chunk) },
        "expected" => expected(entry_rows, export_rows, reference_rows),
        "users" => users_for(entries)
      }
      { "manifest" => manifest, "chunks" => chunks }
    end

    private

    attr_reader :limits

    def timed(timings, name)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
      yield
    ensure
      timings[name] = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started
    end

    # [import, chunks applied this run]. A chunk an earlier run applied is
    # acknowledged, not applied again.
    def import!(company, export)
      authorize = lambda do |locked_company|
        raise Refused, "The operator can't administer the practice company" unless self.class.operator_access?(@operator.reload, locked_company)
      end
      TenantScope.with_company(company.id) do
        importer = Timekeeping::StaffTimeHistory::Importer.new(company: company, actor: @operator, authorize: authorize)
        import = importer.start!(manifest: export.fetch("manifest"))
        applied = export.fetch("chunks").each_with_index.count do |chunk, index|
          importer.apply_chunk!(import_id: import.id, index: index, chunk: chunk).applied
        end
        [ import.reload, applied ]
      end
    rescue Timekeeping::StaffTimeHistory::Error => error
      raise RecordFailed, "Staff time history import refused (#{error.code})", cause: nil
    end

    def rows(table)
      @source.rows(table)
    end

    # Refuses a snapshot without a table the export reads; an empty one is
    # fine. A PostgresSource would otherwise answer no rows for a missing
    # timekeeping table.
    def require_tables!
      missing = REQUIRED_TABLES.reject { |table| @source.table?(table) }
      raise SourceError, "The cornerstone-tax snapshot has no #{missing.join(', ')} table" if missing.any?
    end

    # The newest change the export holds, or a fixed epoch for an empty snapshot.
    def snapshot_as_of
      stamps = %w[time_entries time_entry_allocations report_exports].flat_map do |table|
        rows(table).flat_map { |row| [ row["updated_at"], row["created_at"] ] }
      end
      stamps.compact.map { |stamp| time(stamp) }.max || Time.utc(2000, 1, 1)
    end

    # Without dates, everything Tax has recorded, through the day it was
    # generated (Guam time).
    def resolve_range(entries, generated_at)
      dates = entries.map { |entry| date(entry["work_date"]) }
      today = generated_at.in_time_zone(BUSINESS_TIMEZONE).to_date
      finish = [ dates.max, today ].compact.max
      [ dates.min, finish ].compact.min..finish
    end

    def entry_row(entry, lines, correction)
      if entry["break_minutes"]&.negative?
        raise RecordFailed, "time entry #{entry['id']} has a negative break; correct it in Tax before exporting"
      end

      row = {
        "id" => entry["id"],
        "work_version" => entry["work_version"],
        "user_id" => entry["user_id"],
        "work_date" => entry["work_date"],
        "clock_in_at" => entry["clock_in_at"],
        "clock_out_at" => entry["clock_out_at"],
        "start_time" => local_time(entry["start_time"]),
        "end_time" => local_time(entry["end_time"]),
        "hours" => entry["hours"],
        "break_minutes" => entry["break_minutes"],
        "entry_method" => entry["entry_method"],
        "status" => entry["status"],
        "approval_status" => entry["approval_status"],
        "overtime_status" => entry["overtime_status"],
        "client_id" => entry["client_id"],
        "category_id" => entry["service_type_id"],
        "task_id" => entry["service_task_id"],
        "tax_return_id" => entry["tax_return_id"],
        "period_type" => entry["period_type"],
        "period_start" => entry["period_start"],
        "locked_at" => entry["locked_at"],
        "updated_at" => entry["updated_at"],
        "allocations" => lines.map { |line| allocation_row(line) }
      }
      correction ? row.merge("correction" => correction) : row
    end

    def allocation_row(line)
      {
        "id" => line["id"],
        "position" => line["position"],
        "hours" => line["hours"],
        "client_id" => line["client_id"],
        "category_id" => line["service_type_id"],
        "task_id" => line["service_task_id"],
        "period_type" => line["period_type"],
        "period_start" => line["period_start"]
      }
    end

    # A time column as staff see it (Guam time). Tax keeps UTC times of day,
    # which the snapshot reads as "HH:MM:SS" text.
    def local_time(value)
      return nil if value.nil?

      time = value.is_a?(String) ? ActiveSupport::TimeZone["UTC"].parse("2000-01-01 #{value}") : value
      time&.in_time_zone(BUSINESS_TIMEZONE)&.strftime("%H:%M")
    end

    def export_row(export)
      {
        "public_id" => export["public_id"],
        "export_type" => export["export_type"],
        "checksum" => export["checksum"],
        "state" => export["state"],
        "readiness_status" => export["readiness_status"],
        "protects_entries" => export["protects_entries"],
        "start_date" => export["start_date"],
        "end_date" => export["end_date"],
        "generated_at" => export["generated_at"],
        "stale_at" => export["stale_at"],
        "stale_reason" => export["stale_reason"],
        "entry_ids" => Array(export["entry_ids"]),
        "summary" => export["summary"].is_a?(Hash) ? export["summary"] : {}
      }
    end

    # The newest correction reason recorded for each entry's edits, with who
    # gave it and when.
    def corrections_for(entry_ids)
      logs = rows("audit_logs").select do |log|
        log["auditable_type"] == "TimeEntry" && entry_ids.include?(log["auditable_id"]) && log["action"] == "updated" &&
          log["metadata"].to_s.include?(CORRECTION_MARKER)
      end
      emails = rows("users").to_h { |user| [ user["id"], user["email"] ] }
      logs.sort_by { |log| [ log["auditable_id"], time(log["created_at"]), log["id"] ] }.group_by { |log| log["auditable_id"] }
        .transform_values do |entry_logs|
          log = entry_logs.last
          {
            "reason" => log["metadata"].split(CORRECTION_MARKER, 2).last.strip,
            "authorized_by" => log["user_id"] && (emails[log["user_id"]] || "Tax user ##{log['user_id']}"),
            "authorized_at" => timestamp(log["created_at"])
          }
        end
    end

    def references_for(entries, entry_ids)
      tax_returns = entries.select { |entry| entry["tax_return_id"] }.map do |entry|
        tax_return = @source.find("tax_returns", entry["tax_return_id"])
        { "kind" => "tax_return", "id" => entry["tax_return_id"], "entry_id" => entry["id"],
          "label" => tax_return && return_label(tax_return), "status" => tax_return&.fetch("filing_status", nil) }.compact
      end
      tasks = rows("operation_tasks").select { |task| entry_ids.include?(task["linked_time_entry_id"]) }
        .sort_by { |task| [ task["linked_time_entry_id"], task["id"] ] }.map do |task|
          { "kind" => "operation_task", "id" => task["id"], "entry_id" => task["linked_time_entry_id"], "client_id" => task["client_id"],
            "label" => task["title"].to_s.strip.presence, "status" => task["status"] }.compact
        end
      (tax_returns + tasks).sort_by { |row| [ row["entry_id"], row["kind"], row["id"] ] }
    end

    def return_label(tax_return)
      client = @source.find("clients", tax_return["client_id"])
      "#{tax_return['tax_year']} #{tax_return['return_type'].to_s.humanize.downcase} return · #{client && display_name(client)}".strip
    end

    # Tax's Client#display_name.
    def display_name(client)
      client["business_name"].to_s.strip.presence || "#{client['first_name']} #{client['last_name']}".strip.presence ||
        "Client ##{client['id']}"
    end

    # Entries fill chunks in id order, each with its practice references; a
    # chunk ends at the entry or reference limit. Payroll applies a chunk's
    # exports before its entries, and every saved export must arrive before
    # any entry it protects. Exports that fit in one chunk go in the first,
    # beside its entries, exactly as Tax's exporter lays them out. More than
    # that go in export-only chunks ahead of every entry: Tax would spread
    # them over the first entry chunks, so an export in chunk 2 would land
    # after chunk 1's entries it protects.
    def chunk_slices(entry_rows, export_rows, reference_rows)
      references_by_entry = reference_rows.group_by { |row| row["entry_id"] }
      slices = []
      current = new_slice
      entry_rows.each do |entry|
        refs = references_by_entry.fetch(entry["id"], [])
        if current["entries"].any? &&
           (current["entries"].length >= limits[:entries] || current["practice_references"].length + refs.length > limits[:practice_references])
          slices << current
          current = new_slice
        end
        current["entries"] << entry
        current["practice_references"].concat(refs)
      end
      slices << current
      export_slices = export_rows.each_slice(limits[:exports]).to_a
      if export_slices.length <= 1
        slices.first["exports"] = export_slices.first || []
      else
        slices = export_slices.map { |rows| new_slice.merge("exports" => rows) } + slices.select { |slice| slice["entries"].any? }
      end
      raise RecordFailed, "The staff time history export would need more than #{MAX_CHUNKS} chunks" if slices.length > MAX_CHUNKS

      slices
    end

    def new_slice
      { "entries" => [], "exports" => [], "practice_references" => [] }
    end

    # Names this export: when it was generated and a digest of what it holds.
    def default_export_id(range, generated_at, slices)
      digest = Timekeeping::StaffTimeHistory.checksum("range" => [ range.begin.iso8601, range.end.iso8601 ], "chunks" => slices)
      "tax-sth-#{generated_at.utc.strftime('%Y%m%dT%H%M%SZ')}-#{digest.first(12)}"
    end

    def expected(entry_rows, export_rows, reference_rows)
      by_status = Hash.new(0).merge(APPROVAL_STATES.index_with(0))
      entry_rows.each { |row| by_status[row["approval_status"].presence || "none"] += 1 }
      {
        "entries" => entry_rows.length,
        "allocations" => entry_rows.sum { |row| row["allocations"].length },
        "exports" => export_rows.length,
        "practice_references" => reference_rows.length,
        "recorded_minutes" => entry_rows.sum { |row| Timekeeping::StaffTimeHistory.minutes_for(row["hours"]) },
        "by_approval_status" => by_status
      }
    end

    # Tax users with time in the export, with their role as of now.
    def users_for(entries)
      ids = entries.filter_map { |entry| entry["user_id"] }.to_set
      rows("users").select { |user| ids.include?(user["id"]) }.sort_by { |user| user["id"] }
        .map { |user| normalize("id" => user["id"], "role" => user["role"], "email" => user["email"]) }
    end

    def date(value)
      value.is_a?(String) ? Date.iso8601(value) : value.to_date
    end

    def time(value)
      value.is_a?(String) ? Time.iso8601(value) : value
    end

    # Tax's CanonicalJson.normalize: plain JSON types that survive the
    # browser round trip with the same checksum.
    def normalize(value)
      case value
      when Hash then value.to_h { |key, item| [ key.to_s, normalize(item) ] }
      when Array then value.map { |item| normalize(item) }
      when String then text(value)
      when Symbol then text(value.to_s)
      when true, false, nil then value
      when Integer then integer(value)
      when Float, BigDecimal then number(value)
      when Time, ActiveSupport::TimeWithZone, DateTime then timestamp(value)
      when Date then value.iso8601
      else raise RecordFailed, "A #{value.class.name} can't be written to the staff time history export"
      end
    end

    # A time as UTC ISO 8601 to the second, or nil.
    def timestamp(value)
      return nil if value.nil?

      (value.respond_to?(:getutc) ? value.getutc : value.utc).iso8601
    end

    def text(value)
      string = value.encoding == Encoding::UTF_8 ? value : value.encode(Encoding::UTF_8)
      raise RecordFailed, "Staff time history text isn't valid UTF-8" unless string.valid_encoding?

      string
    end

    def integer(value)
      raise RecordFailed, "A staff time history number is too large to send" if value.abs > MAX_SAFE_INTEGER

      value
    end

    def number(value)
      raise RecordFailed, "A staff time history number isn't finite" unless value.finite?

      decimal = BigDecimal(value.to_s)
      return integer(decimal.to_i) if decimal.frac.zero?

      float = decimal.to_f
      raise RecordFailed, "A staff time history number isn't finite" unless float.finite?
      return integer(float.to_i) if (float % 1).zero?
      raise RecordFailed, "A staff time history number would be written in exponent form" if float.to_s.include?("e")

      float
    end
  end
end
