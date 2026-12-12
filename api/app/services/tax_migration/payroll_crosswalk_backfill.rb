# frozen_string_literal: true

module TaxMigration
  # Fills the native Tax ID columns Payroll keeps beside its legacy
  # cornerstone-tax IDs (p4.04, #996), from the crosswalk an organization's
  # Tax migration recorded (LegacyTaxIdMapping), and links migrated history to
  # the native time entries the Staff Time History import (#841) recorded:
  #
  # - work_hour_client_links, work_hour_rows and work_hour_staff_links: the
  #   native client, service type, service task and Payroll user;
  #   work_hour_rows.native_entry_ids from entry_ids;
  # - timekeeping_work_lines (#833) recorded against cornerstone-tax choices:
  #   the native client, service type and service task;
  # - practice_operation_tasks.linked_time_entry_id from
  #   legacy_time_entry_id.
  #
  # A native time entry is the current TimekeepingHistoryEntryRevision of
  # that legacy entry (the newest accepted revision, or a held correction
  # someone accepted) in one of the organization's companies.
  #
  # Only native columns are written. Every legacy column keeps its value, so
  # today's readers (which p4.05 switches over) see no change, and an
  # overlapping legacy and native ID never collides. A staff member the
  # crosswalk didn't bind (terminated or unlinked) keeps native_user_id nil
  # and their legacy tax_user_id, and is counted, not failed. A native value
  # already set is never overwritten: one that no longer matches the
  # crosswalk is counted as conflicting, and so is a time entry another task
  # already links.
  #
  # Before it reads or writes anything it refuses what Runner refuses: a demo
  # or inactive organization, an isolated Tax runtime it can't verify, and an
  # operator who isn't active firm staff (OPERATOR_ROLES). It also refuses
  # while the RLS context guard is off, since only the Payroll system scope
  # may record a work line's native IDs (TimekeepingWorkLineGuards). It reads
  # the crosswalk in an audited Tax system scope, then each company's work
  # lines and history in that company's scope, writing that company's lines
  # in the system scope; work_hour_* in the system scope; and links tasks in
  # a second Tax system scope. No scope nests in another. The run commits as
  # one transaction and ends with a Tax audit entry holding only counts.
  #
  #   TaxMigration::PayrollCrosswalkBackfill.new(organization:, operator:).run!
  class PayrollCrosswalkBackfill
    REASON = "Backfill Payroll's native Tax IDs from the legacy crosswalk"
    ACTION = "tax_migration_payroll_crosswalk_backfill"
    SOURCE_INSTANCE = TimekeepingPracticeChoice::DEFAULT_SOURCE
    SLICE = 1_000
    # Firm staff who may run it; every employee, client, supervisor and Tax
    # client login is refused.
    OPERATOR_ROLES = %w[super_admin admin org_admin manager accountant tax_only].freeze

    CLIENT = { "tax_client_id" => %w[native_tax_client_id tax_client] }.freeze
    STAFF = { "tax_user_id" => %w[native_user_id tax_user] }.freeze
    WORK_HOUR_ROW = {
      **CLIENT, "category_id" => %w[native_category_id practice_service_type],
      "task_id" => %w[native_task_id practice_service_task], **STAFF
    }.freeze
    WORK_LINE = {
      "client_source_id" => %w[native_tax_client_id tax_client], "category_source_id" => %w[native_category_id practice_service_type],
      "task_source_id" => %w[native_task_id practice_service_task]
    }.freeze
    TASK = { "legacy_time_entry_id" => %w[linked_time_entry_id time_entry] }.freeze
    ENTITY_TYPES = [ CLIENT, WORK_HOUR_ROW, WORK_LINE ].flat_map { |fields| fields.values.map(&:last) }.uniq.freeze

    # tables: { table => { "updated", "unchanged", "conflicting",
    # "unmapped" => { native column => rows }, and for staff columns
    # "terminated_or_unlinked_staff_rows" } }. Counts only.
    Report = Data.define(:organization_id, :tables) do
      def ok?
        tables.values.all? { |counts| counts["conflicting"].zero? && counts["unmapped"].values.all?(&:zero?) }
      end

      def updated
        tables.values.sum { |counts| counts["updated"] }
      end

      def to_h
        { "organization_id" => organization_id, "ok" => ok?, "updated" => updated, "tables" => tables }
      end
    end

    def initialize(organization:, operator:)
      @organization = organization
      @operator = operator
    end

    def run!
      refuse_unless_ready!
      report = ActiveRecord::Base.transaction do
        @crosswalk, tasks = TenantScope.as_tax_system(reason: REASON, actor: @operator, organization_id: @organization.id,
          action: "#{ACTION}_read") { [ read_crosswalk, read_tasks ] }
        companies = TenantScope.as_system(reason: REASON) { Company.where(organization_id: @organization.id).order(:id).pluck(:id) }
        @crosswalk["time_entry"] = time_entries(companies)

        tables = { "timekeeping_work_lines" => backfill_work_lines(companies) }
        TenantScope.as_system(reason: REASON) do
          tables["work_hour_client_links"] = backfill(WorkHourClientLink, CLIENT)
          tables["work_hour_rows"] = backfill(WorkHourRow, WORK_HOUR_ROW, entries: true)
          tables["work_hour_staff_links"] = backfill(WorkHourStaffLink, STAFF)
        end
        TenantScope.as_tax_system(reason: REASON, actor: @operator, organization_id: @organization.id, action: "#{ACTION}_link") do
          tables["practice_operation_tasks"] = link_tasks(tasks)
          result = Report.new(organization_id: @organization.id, tables: tables.sort.to_h)
          TaxAuditLog.append!(organization_id: @organization.id, actor_type: "staff", actor_user_id: @operator.id,
            event_category: "mutation", action: ACTION, outcome: "success", reason: REASON, metadata: result.to_h)
          result
        end
      end
      PayrollTelemetry.log(:info, ACTION, organization_id: @organization.id, ok: report.ok?, updated: report.updated)
      report
    end

    private

    def refuse_unless_ready!
      unless @organization.is_a?(Organization) && @organization.persisted?
        raise Refused, "Crosswalk backfill needs a saved organization"
      end

      @organization.reload
      raise Refused, "Crosswalk backfill refuses a demo organization" if @organization.demo?
      raise Refused, "Crosswalk backfill needs an active organization" unless @organization.active?
      raise Refused, "Crosswalk backfill needs a saved operator user" unless @operator.is_a?(User) && @operator.persisted?
      @operator.reload
      raise Refused, "Crosswalk backfill needs an active staff operator" unless @operator.active? && OPERATOR_ROLES.include?(@operator.role)
      raise Refused, "Crosswalk backfill needs the RLS context guard on" unless RlsContextGuard.enabled?

      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
      raise Refused, "Crosswalk backfill refused: #{error.message}", cause: nil
    end

    def read_crosswalk
      ENTITY_TYPES.index_with { |entity_type| LegacyTaxIdMapping.native_ids(@organization, entity_type) }
    end

    # Every task that has, or could take, a linked time entry: the links in
    # use decide which entries are already taken.
    def read_tasks
      tasks = PracticeOperationTask.for_organization(@organization)
      tasks.where.not(legacy_time_entry_id: nil).or(tasks.where.not(linked_time_entry_id: nil))
        .order(:id).pluck(:id, :legacy_time_entry_id, :linked_time_entry_id)
        .map { |id, legacy, linked| { "id" => id, "legacy_time_entry_id" => legacy, "linked_time_entry_id" => linked } }
    end

    # { legacy entry ID => native entry ID }: each entry's current revision
    # (Timekeeping::StaffTimeHistory.current_revisions). An entry recorded in
    # two of the organization's companies is ambiguous and maps to nothing.
    def time_entries(companies)
      found = companies.each_with_object({}) do |company_id, entries|
        TenantScope.with_company(company_id) do
          Timekeeping::StaffTimeHistory.current_revisions(Company.find(company_id)).pluck(:source_entry_id, :id)
            .each { |legacy_id, native_id| (entries[legacy_id] ||= []) << native_id }
        end
      end
      found.filter_map { |legacy_id, native_ids| [ legacy_id, native_ids.first ] if native_ids.one? }.to_h
    end

    # Each company's lines are read in that company's scope; only the system
    # scope may record their native IDs, and each UPDATE stays pinned to the
    # company it read.
    def backfill_work_lines(companies)
      companies.map do |company_id|
        counts, changes = TenantScope.with_company(company_id) do
          lines = TimekeepingWorkLine.joins(:client_choice)
            .where(company_id: company_id, timekeeping_practice_choices: { source_instance: SOURCE_INSTANCE })
          collect(TimekeepingWorkLine, WORK_LINE, lines)
        end
        TenantScope.as_system(reason: REASON) { write!(TimekeepingWorkLine, changes, { "company_id" => company_id }) }
        counts
      end.reduce(empty_counts(WORK_LINE)) { |sum, counts| merge_counts(sum, counts) }
    end

    def backfill(model, fields, entries: false)
      counts, changes = collect(model, fields, model.where(organization_id: @organization.id), entries: entries)
      write!(model, changes, { "organization_id" => @organization.id })
      counts
    end

    # [counts, changes] for the rows of scope.
    def collect(model, fields, scope, entries: false)
      columns = fields.flat_map { |legacy, (native, _)| [ legacy, native ] }
      columns += %w[entry_ids native_entry_ids] if entries
      rows = scope.order(:id).pluck(model.arel_table[:id], *columns.map { |column| model.arel_table[column] })
        .map { |values| %w[id].concat(columns).zip(values).to_h }
      counts = empty_counts(fields, entries: entries)
      [ counts, rows.filter_map { |row| plan(row, fields, counts, entries: entries) } ]
    end

    # The native values row still needs ({ "id" => ..., column => value }),
    # or nil, tallying the row's outcome in counts.
    def plan(row, fields, counts, entries: false)
      change = {}
      conflicting = false
      fields.each do |legacy, (native, entity_type)|
        next if row[legacy].nil?

        desired = @crosswalk.fetch(entity_type)[row[legacy]]
        if desired.nil?
          entity_type == "tax_user" ? counts["terminated_or_unlinked_staff_rows"] += 1 : counts["unmapped"][native] += 1
          conflicting ||= !row[native].nil?
        elsif row[native].nil?
          change[native] = desired
        else
          conflicting ||= row[native] != desired
        end
      end
      if entries
        desired = native_entries(row["entry_ids"])
        counts["unmapped"]["native_entry_ids"] += 1 if desired.nil?
        if row["native_entry_ids"].empty?
          change["native_entry_ids"] = desired if desired.present?
        else
          conflicting ||= row["native_entry_ids"] != desired
        end
      end

      outcome = if conflicting then "conflicting"
      elsif change.empty? then "unchanged"
      else "updated"
      end
      counts[outcome] += 1
      change.merge("id" => row["id"]) if outcome == "updated"
    end

    # The native entry IDs for legacy entry_ids, in order and once each, or
    # nil when any of them has no native entry.
    def native_entries(legacy_ids)
      native = Array(legacy_ids).map { |id| @crosswalk["time_entry"][Integer(id, exception: false)] }
      native.include?(nil) ? nil : native.uniq
    end

    # A task links its migrated entry's native entry once, and only while no
    # other task links it (the link is unique per organization).
    def link_tasks(tasks)
      linked = tasks.filter_map { |task| task["linked_time_entry_id"] }.tally
      counts = empty_counts(TASK)
      changes = tasks.filter_map do |task|
        next if task["legacy_time_entry_id"].nil?

        change = plan(task, TASK, counts)
        next unless change

        native = change.fetch("linked_time_entry_id")
        next change if (linked[native] = linked.fetch(native, 0) + 1) == 1

        counts["updated"] -= 1
        counts["conflicting"] += 1
        nil
      end
      write!(PracticeOperationTask, changes, { "organization_id" => @organization.id })
      counts
    end

    # Writes every change in slices: one UPDATE ... FROM (VALUES ...) each,
    # setting only native columns still empty in the table, and fails if
    # any row didn't take its change.
    def write!(model, changes, tenant)
      connection = model.connection
      changes.group_by { |change| change.keys.sort }.each do |keys, group|
        columns = keys - %w[id]
        group.each_slice(SLICE) do |slice|
          values = slice.map do |change|
            "(#{keys.map { |key| typed(connection, model, key, change[key]) }.join(', ')})"
          end
          empty = columns.map do |column|
            column == "native_entry_ids" ? "t.#{column} = '[]'::jsonb" : "t.#{column} IS NULL"
          end
          sql = <<~SQL
            UPDATE #{model.quoted_table_name} AS t SET #{columns.map { |column| "#{column} = v.#{column}" }.join(', ')}
            FROM (VALUES #{values.join(', ')}) AS v(#{keys.join(', ')})
            WHERE t.id = v.id AND #{tenant.map { |column, id| "t.#{column} = #{Integer(id)}" }.join(' AND ')}
              AND #{empty.join(' AND ')}
          SQL
          written = connection.update(sql, "#{model.name} native ID backfill")
          raise Error, "#{model.table_name} native ID backfill wrote #{written} of #{slice.size} rows" unless written == slice.size
        end
      end
    end

    def typed(connection, model, column, value)
      return "#{connection.quote(value.to_json)}::jsonb" if column == "native_entry_ids"

      "#{Integer(value)}::#{model.columns_hash.fetch(column).sql_type}"
    end

    def empty_counts(fields, entries: false)
      natives = fields.values.reject { |_, entity_type| entity_type == "tax_user" }.map(&:first)
      natives << "native_entry_ids" if entries
      counts = { "updated" => 0, "unchanged" => 0, "conflicting" => 0, "unmapped" => natives.index_with { 0 } }
      counts["terminated_or_unlinked_staff_rows"] = 0 if fields.values.any? { |_, entity_type| entity_type == "tax_user" }
      counts
    end

    def merge_counts(sum, counts)
      sum.merge(counts) { |_, a, b| a.is_a?(Hash) ? merge_counts(a, b) : a + b }
    end
  end
end
