# frozen_string_literal: true

module TaxMigration
  # Migrates cornerstone-tax Tables 13-22 (spec section 6) into one Payroll
  # organization (#995): operations templates, template tasks, client
  # assignments, cycles and tasks, daily tasks, transmittals, notifications,
  # firm settings and the Tax audit history. Runner calls it after Tables
  # 1-12, inside the same audited Tax system scope; it never runs on its own.
  #
  # Rows are found again by legacy_source_id (and template tasks by the
  # practice_operation_template_task crosswalk), so a rerun writes nothing.
  # A staff reference binds to the Payroll login LegacyUsers bound, and is
  # left empty (counted in staff_references_unbound) for terminated,
  # unlinked or unverified staff.
  #
  # Where Payroll is stricter than the legacy app (each counted in
  # adjustments, never silent):
  # - payroll templates, their tasks, assignments, cycles and cycle tasks
  #   arrive as read-only history (legacy_readonly), inactive and never
  #   generating: payroll runs live on the Payroll Run Board. Active legacy
  #   payroll assignments are counted as a cutover precondition.
  # - A template whose name is held by another template becomes
  #   "<name> (legacy)".
  # - Daily task statuses Payroll lacks are normalized (DAILY_STATUSES), and
  #   every other enum maps through EnumAudit::RULES.
  # - A template task's legacy due offset anchors on the cycle's period
  #   (DUE_OFFSET_FROM), and one in hours becomes the whole days that land
  #   on the same due date; one Payroll still can't hold is dropped.
  # - A done task, sent transmittal or sent notification without its
  #   timestamp takes the legacy row's updated_at.
  # - A proof link that isn't https moves into the evidence note.
  # - Only firm branding and contact settings are mapped (SETTINGS);
  #   timekeeping settings stay with timekeeping, and the rest are counted.
  # - Timekeeping-only audit entries are left out (timekeeping_audit_log?),
  #   and every imported entry's metadata is sanitized by TaxAuditLog and has
  #   long digit runs redacted, so no bank number reaches tax_audit_logs.
  class TablesThirteenToTwentyTwo
    include TableWriter

    TABLES = {
      "operation_templates" => "practice_operation_templates",
      "operation_template_tasks" => "practice_operation_template_tasks",
      "client_operation_assignments" => "practice_client_operation_assignments",
      "operation_cycles" => "practice_operation_cycles", "operation_tasks" => "practice_operation_tasks",
      "daily_tasks" => "practice_daily_tasks", "transmittals" => "tax_transmittals",
      "notifications" => "tax_practice_notifications", "settings" => "tax_practice_settings", "audit_logs" => "tax_audit_logs"
    }.freeze
    LEGACY_NAME_SUFFIX = " (legacy)"
    TEMPLATE_NAME_LIMIT = 120
    # Legacy daily task statuses Payroll doesn't have.
    DAILY_STATUSES = { "done" => "completed" }.freeze
    # Legacy cycle_start and cycle_end are the cycle's period_start and
    # period_end (cornerstone-tax GenerateOperationCycleService).
    DUE_OFFSET_FROM = { "cycle_start" => "period_start", "cycle_end" => "period_end" }.freeze
    HOURS_PER_DAY = 24
    NOTIFICATION_KINDS = {
      "documents_needed" => "document_request", "ready_to_sign" => "return_update", "return_filed" => "return_update",
      "ready_for_pickup" => "return_update", "status_changed" => "return_update"
    }.freeze
    # Legacy setting key => TaxPracticeSetting field. Both the older firm_*
    # keys and the report_* keys the legacy reports print are firm branding.
    SETTINGS = {
      "firm_name" => :firm_name, "report_business_name" => :firm_name, "firm_address" => :firm_address,
      "report_address" => :firm_address, "firm_phone" => :firm_phone, "report_phone" => :firm_phone,
      "firm_email" => :firm_email, "report_email" => :firm_email
    }.freeze
    SETTING_LIMITS = { firm_name: 200, firm_address: 500, firm_phone: 40, firm_email: 320 }.freeze
    # Timekeeping settings (rounding, overtime, clock-in, schedules, pay
    # periods) belong to payroll-timekeeping-aire-move.
    TIMEKEEPING_SETTING = /\A(?:time_|overtime_|early_clock_in_|clock_|schedule_|pay_period_)/
    # Audit entries about these legacy records are timekeeping-only.
    TIMEKEEPING_AUDITABLE_TYPES = %w[
      TimeEntry TimePeriodLock TimeCategory TimeEntryAllocation TimeEntryBreak Schedule ScheduleTimePreset ReportExport
    ].freeze
    # A User entry is timekeeping-only when its action is a schedule, time or
    # clock action, or every field it changed is a timekeeping field.
    TIMEKEEPING_USER_ACTION = /\A(?:schedule|time|clock)_/
    TIMEKEEPING_USER_FIELDS = %w[flexible_hours].freeze
    # Legacy auditable type => [Payroll resource type, crosswalk entity type].
    AUDIT_RESOURCES = {
      "Client" => [ "TaxClient", "tax_client" ], "TaxReturn" => [ "TaxReturn", "tax_return" ], "User" => [ "User", "tax_user" ],
      "ServiceType" => [ "PracticeServiceType", "practice_service_type" ],
      "ServiceTask" => [ "PracticeServiceTask", "practice_service_task" ],
      "OperationTemplateTask" => [ "PracticeOperationTemplateTask", "practice_operation_template_task" ]
    }.freeze
    # Eight or more digits, optionally spaced or dashed (long enough for a
    # routing or account number), unless the run is exactly one standalone
    # ISO date. Ruby and PostgreSQL read the same pattern (Parity checks
    # stored metadata with it).
    DIGIT_RUN_PATTERN = '(?<!\d)(?!\d{4}-\d{2}-\d{2}(?![ -]?\d))\d(?:[ -]?\d){7,}'
    DIGIT_RUN = Regexp.new(DIGIT_RUN_PATTERN)
    LONG_NUMBER = 10_000_000
    REDACTED = TaxAuditLog::REDACTED

    attr_reader :stats, :adjustments

    def initialize(source:, organization:, staff:)
      @source = source
      @organization = organization
      @staff = staff
      @actors = LegacyActors.new(source)
      @crosswalk = {}
      @templates = {}
      @assignments = {}
      @cycles = {}
      @stats = TableWriter.empty_stats(TABLES.keys)
      @adjustments = Hash.new(0)
    end

    def run!
      import_operation_templates
      import_operation_template_tasks
      import_client_operation_assignments
      import_operation_cycles
      import_operation_tasks
      import_daily_tasks
      import_transmittals
      import_notifications
      import_settings
      import_audit_logs
      self
    end

    # Whether a legacy audit_logs row is timekeeping-only (Parity counts the
    # same rows as excluded).
    def self.timekeeping_audit_log?(row)
      type = row["auditable_type"].to_s
      return true if TIMEKEEPING_AUDITABLE_TYPES.include?(type)
      return false unless type == "User"

      fields = changes_of(row).then { |changes| changes.is_a?(Hash) ? changes.keys.map(&:to_s) : [] }
      row["action"].to_s.match?(TIMEKEEPING_USER_ACTION) || (fields.any? && (fields - TIMEKEEPING_USER_FIELDS).empty?)
    end

    # :mapped, :timekeeping or :unmapped for a legacy setting key.
    def self.setting_disposition(key)
      key = key.to_s
      return :mapped if SETTINGS.key?(key)

      key.match?(TIMEKEEPING_SETTING) ? :timekeeping : :unmapped
    end

    # A legacy changes_made value: JSON text is parsed, anything else is kept.
    def self.changes_of(row)
      changes = row["changes_made"]
      return changes unless changes.is_a?(String)

      JSON.parse(changes)
    rescue JSON::ParserError
      changes
    end

    private

    # 13. operation_templates -> practice_operation_templates
    def import_operation_templates
      existing = legacy_records(PracticeOperationTemplate)
      names = PracticeOperationTemplate.for_organization(@organization).pluck(:id, :name).to_h { |id, name| [ name.downcase, id ] }
      each_row("operation_templates") do |row|
        template = existing[row["id"].to_s] || new_record(PracticeOperationTemplate)
        category = enum("operation_templates", "category", row)
        payroll = category == "payroll"
        active = row["is_active"] != false
        auto = row["auto_generate"] != false
        @adjustments["payroll_templates_deactivated"] += 1 if payroll && (active || auto)
        recurrence = enum("operation_templates", "recurrence_type", row)
        assign("operation_templates", row, template,
          name: template_name(row, template, names), description: limited(row["description"], 2_000),
          category: category, recurrence_type: recurrence,
          recurrence_interval: recurrence == "custom" ? row["recurrence_interval"] : nil,
          is_active: active && !payroll, auto_generate: auto && !payroll, legacy_readonly: payroll,
          created_by_id: staff_id(row["created_by_id"]), **legacy_keys(row)
        )
        names.delete_if { |_name, id| id == template.id } if template.persisted?
        write("operation_templates", template)
        names[template.name.downcase] = template.id
        @templates[Integer(row["id"])] = template
      end
    end

    # The legacy name, or "<name> (legacy)" when another template holds it.
    def template_name(row, template, names)
      name = squished(row["name"], TEMPLATE_NAME_LIMIT).to_s
      suffixed = "#{name.first(TEMPLATE_NAME_LIMIT - LEGACY_NAME_SUFFIX.length)}#{LEGACY_NAME_SUFFIX}"
      candidate = [ name, suffixed ].find { |option| [ nil, template.id ].include?(names[option.downcase]) }
      fail_row!("operation_templates", row, "name conflict") unless candidate
      @adjustments["operation_template_name_disambiguated"] += 1 unless candidate == name
      candidate
    end

    # 14. operation_template_tasks -> practice_operation_template_tasks
    # (crosswalk practice_operation_template_task), in one transaction.
    # Every dependency must name a task of the same template in this
    # snapshot, and the graph must be acyclic, before anything is written.
    # Dependencies are remapped once every task has its native ID, so a
    # forward or out-of-order reference remaps like any other; edges a task
    # loses are dropped before any are added, so reversing one (B -> A to
    # A -> B) never passes through a cycle.
    def import_operation_template_tasks
      validate_template_task_graph!
      existing = mapped_records(PracticeOperationTemplateTask, "practice_operation_template_task")
      tasks = {}
      outcomes = {}
      ActiveRecord::Base.transaction(requires_new: true) do
        each_row("operation_template_tasks") do |row|
          template = template_for("operation_template_tasks", row)
          task = existing[mapped("practice_operation_template_task", row["id"])] ||
            adopted(PracticeOperationTemplateTask, row) || new_record(PracticeOperationTemplateTask)
          assign("operation_template_tasks", row, task,
            practice_operation_template_id: template.id, title: squished(row["title"], 200).to_s,
            description: limited(row["description"], 2_000), position: position(row["position"]), **due_offset(row),
            default_assignee_id: staff_id(row["default_assignee_id"]), evidence_required: row["evidence_required"] == true,
            is_active: row["is_active"] != false, legacy_readonly: template.legacy_readonly, **legacy_keys(row)
          )
          outcomes[row["id"]] = write("operation_template_tasks", task, "practice_operation_template_task", row, tally: false)
          tasks[row["id"]] = task
        end
        dependencies = {}
        each_row("operation_template_tasks") do |row|
          ids = template_task_ids("operation_template_tasks", row, row["dependency_template_task_ids"])
          dependencies[row["id"]] = ids unless tasks.fetch(row["id"]).dependency_template_task_ids == ids
        end
        each_row("operation_template_tasks") do |row|
          next unless dependencies.key?(row["id"])

          task = tasks.fetch(row["id"])
          task.dependency_template_task_ids &= dependencies.fetch(row["id"])
          write("operation_template_tasks", task, tally: false, touch: false)
        end
        each_row("operation_template_tasks") do |row|
          task = tasks.fetch(row["id"])
          task.dependency_template_task_ids = dependencies.fetch(row["id"], task.dependency_template_task_ids)
          write("operation_template_tasks", task, tally: false, touch: false)
          outcome = outcomes.fetch(row["id"])
          count("operation_template_tasks", outcome == "unchanged" && dependencies.key?(row["id"]) ? "updated" : outcome)
        end
      end
    end

    # Each dependency names a task of the same template in this snapshot (an
    # older crosswalk entry never stands in for one), and no task depends on
    # itself through them.
    def validate_template_task_graph!
      graph = {}
      each_row("operation_template_tasks") do |row|
        graph[Integer(row["id"])] = Array(row["dependency_template_task_ids"]).map do |legacy_id|
          source_template_task("operation_template_tasks", row, legacy_id, row["operation_template_id"])
        end
      end
      each_row("operation_template_tasks") do |row|
        reached = Set.new
        pending = graph.fetch(Integer(row["id"])).dup
        while (id = pending.pop)
          fail_row!("operation_template_tasks", row, "dependencies form a cycle") if id == Integer(row["id"])
          pending.concat(graph.fetch(id)) if reached.add?(id)
        end
      end
    end

    # A legacy template task ID that is in this snapshot, under the template.
    def source_template_task(table, row, legacy_id, template_id)
      task = @source.find("operation_template_tasks", legacy_id)
      fail_row!(table, row, "unmigrated template task #{Integer(legacy_id)}") unless task
      unless Integer(task["operation_template_id"]) == Integer(template_id)
        fail_row!(table, row, "template task #{Integer(legacy_id)} belongs to another template")
      end
      Integer(legacy_id)
    end

    # The due offset's three fields together, or none (counted) when the
    # legacy row has only some of them or a value Payroll doesn't know.
    def due_offset(row)
      none = { due_offset_value: nil, due_offset_unit: nil, due_offset_from: nil }
      value = row["due_offset_value"]
      unit = EnumAudit.key(row["due_offset_unit"])
      from = EnumAudit.key(row["due_offset_from"])
      return none if [ value, unit, from ].all?(&:nil?)

      from = DUE_OFFSET_FROM.fetch(from, from)
      value &&= Integer(value)
      # Legacy hours count from the period's midnight, so their floor in
      # days is the same due date.
      value, unit, hours = value.div(HOURS_PER_DAY), "days", true if unit == "hours" && value
      if value.nil? || PracticeOperationTemplateTask::OFFSET_UNITS.exclude?(unit) ||
          PracticeOperationTemplateTask::OFFSET_FROM.exclude?(from) || !value.between?(-366, 366)
        @adjustments["template_task_due_offset_dropped"] += 1
        return none
      end
      @adjustments["template_task_due_offset_hours_converted"] += 1 if hours
      { due_offset_value: value, due_offset_unit: unit, due_offset_from: from }
    end

    # Legacy template task IDs, each in this snapshot under the row's
    # template, as native ones in order; anything else fails the row.
    def template_task_ids(table, row, legacy_ids)
      Array(legacy_ids).map do |legacy_id|
        source_template_task(table, row, legacy_id, row["operation_template_id"])
        mapped("practice_operation_template_task", legacy_id) || fail_row!(table, row, "unmigrated template task #{Integer(legacy_id)}")
      end.uniq
    end

    # 15. client_operation_assignments -> practice_client_operation_assignments
    def import_client_operation_assignments
      existing = legacy_records(PracticeClientOperationAssignment)
      each_row("client_operation_assignments") do |row|
        template = template_for("client_operation_assignments", row)
        assignment = existing[row["id"].to_s] || new_record(PracticeClientOperationAssignment)
        history = template.legacy_readonly
        active = enum("client_operation_assignments", "assignment_status", row) == "active"
        @adjustments["payroll_assignments_active"] += 1 if history && active
        cadence = enum("client_operation_assignments", "cadence_type", row)
        assign("client_operation_assignments", row, assignment,
          tax_client_id: required_mapping("tax_client", row["client_id"]), practice_operation_template_id: template.id,
          cadence_type: cadence, cadence_interval: cadence == "custom" ? row["cadence_interval"] : nil,
          cadence_anchor: row["cadence_anchor"],
          excluded_template_task_ids: template_task_ids("client_operation_assignments", row, row["excluded_template_task_ids"]),
          active_from: row["starts_on"], active_until: row["ends_on"], is_active: active && !history,
          auto_generate: row["auto_generate"] != false && !history, legacy_readonly: history,
          created_by_id: staff_id(row["created_by_id"]), **legacy_keys(row)
        )
        write("client_operation_assignments", assignment)
        @assignments[Integer(row["id"])] = assignment
      end
    end

    # 16. operation_cycles -> practice_operation_cycles. A cycle under a
    # payroll template or assignment is history, generation_mode legacy_import.
    def import_operation_cycles
      existing = legacy_records(PracticeOperationCycle)
      each_row("operation_cycles") do |row|
        template = template_for("operation_cycles", row)
        assignment = row["client_operation_assignment_id"]&.then do |id|
          @assignments.fetch(Integer(id)) { fail_row!("operation_cycles", row, "unmigrated client operation assignment") }
        end
        history = template.legacy_readonly || assignment&.legacy_readonly == true
        mode = enum("operation_cycles", "generation_mode", row)
        cycle = existing[row["id"].to_s] || new_record(PracticeOperationCycle)
        assign("operation_cycles", row, cycle,
          tax_client_id: required_mapping("tax_client", row["client_id"]), practice_operation_template_id: template.id,
          practice_client_operation_assignment_id: assignment&.id, category: template.category,
          cycle_label: squished(row["cycle_label"], 300).to_s, period_start: row["period_start"], period_end: row["period_end"],
          due_on: row["pay_date"], status: enum("operation_cycles", "status", row),
          generation_mode: history ? "legacy_import" : mode,
          generated_at: row["generated_at"], generated_by_id: staff_id(row["generated_by_id"]), legacy_readonly: history,
          **legacy_keys(row)
        )
        write("operation_cycles", cycle)
        @cycles[Integer(row["id"])] = cycle
      end
    end

    # 17. operation_tasks -> practice_operation_tasks. The legacy time entry
    # ID is kept in legacy_time_entry_id; p4.04 links the native entry.
    def import_operation_tasks
      existing = legacy_records(PracticeOperationTask)
      each_row("operation_tasks") do |row|
        cycle = @cycles.fetch(Integer(row["operation_cycle_id"])) { fail_row!("operation_tasks", row, "unmigrated operation cycle") }
        task = existing[row["id"].to_s] || new_record(PracticeOperationTask)
        status = enum("operation_tasks", "status", row)
        done = status == "done"
        completed_at = done ? filled(row["completed_at"], row["updated_at"], "operation_task_completed_at_filled") : nil
        started_at = row["started_at"]
        if started_at.nil? && PracticeOperationTask::WORKING_STATUSES.include?(status)
          started_at = filled(nil, completed_at || row["updated_at"], "operation_task_started_at_filled")
        end
        evidence_note, proof_url = evidence(row)
        assign("operation_tasks", row, task,
          practice_operation_cycle_id: cycle.id,
          practice_operation_template_task_id: row["operation_template_task_id"] &&
            required_mapping("practice_operation_template_task", row["operation_template_task_id"]),
          title: squished(row["title"], 200).to_s, description: limited(row["description"], 2_000),
          position: position(row["position"]), due_on: row["due_at"] && PayrollBusinessClock.date_for(time(row["due_at"])),
          assigned_to_id: staff_id(row["assigned_to_id"]), status: status, started_at: started_at, completed_at: completed_at,
          completed_by_id: done ? staff_id(row["completed_by_id"]) : nil, evidence_required: row["evidence_required"] == true,
          evidence_note: evidence_note, proof_url: proof_url, notes: limited(row["notes"], 10_000),
          legacy_time_entry_id: row["linked_time_entry_id"], legacy_readonly: cycle.legacy_readonly, **legacy_keys(row)
        )
        write("operation_tasks", task)
      end
    end

    # The evidence note and proof link; a link Payroll can't keep (not
    # https) moves into the note rather than being lost.
    def evidence(row)
      note = limited(row["evidence_note"], 5_000)
      url = text(row["proof_url"])
      return [ note, url ] if url.nil? || (url.length <= 2_000 && url.match?(PracticeOperationTask::PROOF_URL))

      @adjustments["operation_task_proof_link_moved_to_note"] += 1
      link = "Legacy proof link: #{url.first(1_000)}"
      # The note gives up room for the link, never the other way round.
      note = note&.first(5_000 - link.length - 1)&.strip.presence
      [ [ note, link ].compact.join("\n"), nil ]
    end

    # 18. daily_tasks -> practice_daily_tasks, each original before the
    # tasks copied from it. copied_from_id is fixed once written.
    def import_daily_tasks
      existing = legacy_records(PracticeDailyTask)
      each_row("daily_tasks", daily_tasks_in_copy_order) do |row|
        task = existing[row["id"].to_s] || new_record(PracticeDailyTask)
        status = daily_status(row["status"])
        done = PracticeDailyTask::DONE_STATUSES.include?(status)
        completed_at = done ? filled(row["completed_at"] || row["status_changed_at"], row["updated_at"], "daily_task_completed_at_filled") : nil
        tax_return_id = row["tax_return_id"] && required_mapping("tax_return", row["tax_return_id"])
        attributes = {
          task_date: row["task_date"], title: squished(row["title"], 300).to_s, description: daily_description(row),
          priority: enum("daily_tasks", "priority", row), status: status,
          position: position(row["position"], PracticeDailyTask::MAX_POSITION), due_on: row["due_date"],
          assigned_to_id: staff_id(row["assigned_to_id"]), created_by_id: staff_id(row["created_by_id"]),
          completed_at: completed_at, completed_by_id: done ? staff_id(row["completed_by_id"]) : nil,
          tax_client_id: daily_client_id(row, tax_return_id), tax_return_id: tax_return_id,
          practice_service_type_id: row["service_type_id"] && required_mapping("practice_service_type", row["service_type_id"]),
          copied_from_id: row["copied_from_id"] && copied_from_id(row, existing), **legacy_keys(row)
        }
        # Both are fixed once written; a later binding change leaves the creator.
        attributes.except!(:created_by_id, :copied_from_id) if task.persisted?
        assign("daily_tasks", row, task, attributes)
        write("daily_tasks", task)
        existing[row["id"].to_s] = task
      end
    end

    def daily_status(value)
      status = EnumAudit.key(value) || "not_started"
      return status if PracticeDailyTask::STATUSES.include?(status)

      @adjustments["daily_task_status_normalized"] += 1
      DAILY_STATUSES.fetch(status) { status.end_with?("reviewing") ? "in_review" : "other" }
    end

    # Legacy comments, with the legacy form or service label Payroll has no
    # column for.
    def daily_description(row)
      form = squished(row["form_service"], 200)
      [ text(row["comments"]), ("Form or service: #{form}" if form) ].compact.join("\n\n").first(5_000).strip.presence
    end

    # The legacy client, else the return's (what PracticeDailyTask fills in).
    def daily_client_id(row, tax_return_id)
      return required_mapping("tax_client", row["client_id"]) if row["client_id"]

      tax_return_id && TaxReturn.for_organization(@organization).find(tax_return_id).tax_client_id
    end

    def copied_from_id(row, existing)
      existing[row["copied_from_id"].to_s]&.id || fail_row!("daily_tasks", row, "unmigrated copied-from daily task")
    end

    # The daily task rows with every original ahead of its copies. A copy of
    # itself, of a task missing from this snapshot, or a copy cycle fails.
    def daily_tasks_in_copy_order
      ordered = []
      placed = Set.new
      each_row("daily_tasks") do |row|
        chain = []
        current = row
        until current.nil? || placed.include?(current["id"])
          fail_row!("daily_tasks", current, "copied-from cycle") if chain.any? { |link| link.equal?(current) }
          chain << current
          original_id = current["copied_from_id"]
          break if original_id.nil?
          fail_row!("daily_tasks", current, "copies itself") if Integer(original_id) == Integer(current["id"])

          current = @source.find("daily_tasks", original_id) || fail_row!("daily_tasks", current, "unmigrated copied-from daily task")
        end
        chain.reverse_each { |link| ordered << link if placed.add?(link["id"]) }
      end
      ordered
    end

    # 19. transmittals -> tax_transmittals. The legacy TR-YYYY-NNNN number is
    # kept as is, and a number another transmittal already holds fails the
    # row. Written without TaxTransmittal's callbacks; its database checks
    # and lifecycle guard still apply, so a sent one never changes again.
    def import_transmittals
      existing = legacy_records(TaxTransmittal)
      numbers = TaxTransmittal.for_organization(@organization).pluck(:transmittal_number, :legacy_source_id).to_h
      each_row("transmittals") do |row|
        number = text(row["transmittal_number"]) || fail_row!("transmittals", row, "missing transmittal number")
        if numbers.key?(number) && numbers[number] != row["id"].to_s
          fail_row!("transmittals", row, "transmittal number held by another transmittal")
        end
        transmittal = existing[row["id"].to_s] || new_record(TaxTransmittal)
        status = enum("transmittals", "status", row)
        sent_at = status == "draft" ? nil : filled(row["sent_at"], row["updated_at"], "transmittal_timestamps_filled")
        acknowledged_at = status == "acknowledged" ? filled(row["acknowledged_at"], row["updated_at"], "transmittal_timestamps_filled") : nil
        assign("transmittals", row, transmittal,
          tax_client_id: required_mapping("tax_client", row["client_id"]),
          tax_return_id: row["tax_return_id"] && required_mapping("tax_return", row["tax_return_id"]),
          transmittal_number: number, status: status, transmittal_date: transmittal_date(row),
          items: transmittal_items(row), notes: limited(row["notes"], 5_000), sent_at: sent_at,
          acknowledged_at: acknowledged_at && [ acknowledged_at, sent_at ].max_by { |value| time(value) },
          created_by_id: staff_id(row["created_by_id"]), legacy_created_by_name: @actors.name(row["created_by_id"]),
          **legacy_keys(row)
        )
        write("transmittals", transmittal, validate: false)
        numbers[number] = row["id"].to_s
      end
    end

    def transmittal_date(row)
      return row["date"] if row["date"].present?

      @adjustments["transmittal_date_filled"] += 1
      PayrollBusinessClock.date_for(time(row["created_at"]))
    end

    # Legacy items as Payroll's { kind, title, description, quantity,
    # amount_cents }: a known kind or document, a title from the first label
    # it has, and whole numbers in range.
    def transmittal_items(row)
      items = row["items"] || []
      fail_row!("transmittals", row, "items are not a list") unless items.is_a?(Array)
      fail_row!("transmittals", row, "too many items") if items.size > TaxTransmittal::MAX_ITEMS

      items.map do |item|
        item = item.is_a?(Hash) ? item.stringify_keys : { "title" => item.to_s }
        title = [ item["title"], item["name"], item["label"], item["description"] ].filter_map { |value| squished(value, 200) }.first
        description = limited(item["description"], 1_000)
        {
          "kind" => TaxTransmittal::ITEM_KINDS.include?(item["kind"]) ? item["kind"] : "document", "title" => title || "Item",
          "description" => (description unless description == title), "quantity" => whole(item["quantity"], 1..9_999),
          "amount_cents" => whole(item["amount_cents"], 0..TaxTransmittal::MAX_CENTS)
        }.compact
      end
    end

    def whole(value, range)
      number = value.is_a?(Integer) ? value : Integer(value.to_s.strip, 10, exception: false)
      number if number && range.cover?(number)
    end

    # 20. notifications -> tax_practice_notifications. An email with a usable
    # address stays an email; an SMS, or an email without one, is recorded
    # as a manual notification. The legacy template and channel stay in
    # metadata.
    def import_notifications
      existing = legacy_records(TaxPracticeNotification)
      each_row("notifications") do |row|
        notification = existing[row["id"].to_s] || new_record(TaxPracticeNotification)
        type = text(row["notification_type"])
        recipient = LegacyUsers.invited_email(row["recipient"])
        recipient = nil unless recipient&.match?(TaxPracticeNotification::EMAIL_FORMAT)
        channel = type == "email" && recipient ? "email" : "manual"
        @adjustments["notifications_recorded_manual"] += 1 if channel == "manual"
        template = text(row["template"])
        status = enum("notifications", "status", row)
        assign("notifications", row, notification,
          tax_client_id: required_mapping("tax_client", row["client_id"]),
          tax_return_id: row["tax_return_id"] && required_mapping("tax_return", row["tax_return_id"]),
          kind: NOTIFICATION_KINDS.fetch(template, "general"), channel: channel, status: status, recipient_email: recipient,
          subject: squished(template&.humanize || "Notification", 200), body_preview: limited(row["content"], 2_000),
          metadata: { "legacy_template" => template&.first(200), "legacy_channel" => type&.first(200) }.compact,
          failure_reason: squished(row["error_message"], 200),
          sent_at: status == "sent" ? filled(row["sent_at"], row["updated_at"], "notification_sent_at_filled") : row["sent_at"],
          **legacy_keys(row)
        )
        write("notifications", notification)
      end
    end

    # 21. settings -> the organization's TaxPracticeSetting row. Only firm
    # branding and contact keys (SETTINGS) are written; two legacy keys that
    # disagree about one field fail the row.
    def import_settings
      setting = TaxPracticeSetting.for_organization(@organization).first || new_record(TaxPracticeSetting)
      written = {}
      each_row("settings") do |row|
        field = SETTINGS[row["key"].to_s]
        unless field
          disposition = self.class.setting_disposition(row["key"])
          @adjustments["settings_#{disposition}_excluded"] += 1
          next count("settings", "skipped")
        end

        setting.assign_normalized(field => limited(row["value"], SETTING_LIMITS.fetch(field)))
        value = setting.public_send(field)
        fail_row!("settings", row, "conflicting #{field}") if written.key?(field) && written[field] != value
        written[field] = value
        write("settings", setting)
      end
    end

    # 22. audit_logs -> tax_audit_logs, only through TaxAuditLog.append!
    # (tax_audit_log_append skips a legacy_source_id it already holds).
    def import_audit_logs
      existing = TaxAuditLog.where(organization_id: @organization.id).where.not(legacy_source_id: nil).pluck(:legacy_source_id).to_set
      each_row("audit_logs") do |row|
        if self.class.timekeeping_audit_log?(row)
          @adjustments["audit_logs_timekeeping_excluded"] += 1
          next count("audit_logs", "skipped")
        end
        # Built on every run, so its adjustments read the same on a rerun.
        entry = audit_entry(row)
        next count("audit_logs", "unchanged") if existing.include?(row["id"].to_s)

        TaxAuditLog.append!(**entry)
        count("audit_logs", "created")
      end
    end

    def audit_entry(row)
      type = row["auditable_type"].to_s
      user_id = row["user_id"]
      resource_type, entity_type = AUDIT_RESOURCES.fetch(type) { [ "Legacy#{type}", nil ] }
      native_id = entity_type && mapped(entity_type, row["auditable_id"])
      {
        organization_id: @organization.id, event_category: "mutation", outcome: "success",
        action: "legacy.#{type.underscore.tr('/', '_')}.#{row['action']}", actor_type: audit_actor_type(user_id),
        actor_user_id: @staff.user_id(user_id), resource_type: resource_type,
        resource_id: native_id&.to_s || "legacy-#{Integer(row['auditable_id'])}", tax_client_id: audit_client_id(type, native_id),
        metadata: audit_metadata(row), occurred_at: time(row["created_at"]), legacy_source_id: row["id"].to_s,
        legacy_actor_name: user_id && (@actors.name(user_id) || "Former user ##{Integer(user_id)}"),
        legacy_actor_email: @actors.email(user_id)
      }
    end

    def audit_actor_type(user_id)
      return "system" if user_id.nil?

      @source.find("users", user_id)&.dig("role") == "client" ? "tax_client" : "staff"
    end

    def audit_client_id(type, native_id)
      return native_id if type == "Client"
      return nil unless type == "TaxReturn" && native_id

      (@return_clients ||= TaxReturn.for_organization(@organization).pluck(:id, :tax_client_id).to_h)[native_id]
    end

    # The legacy changes and note, sanitized by TaxAuditLog and with long
    # digit runs redacted in keys and values. The legacy record's ID stays
    # out of it: resource_id holds it, or the native ID the crosswalk maps it
    # to.
    def audit_metadata(row)
      sanitized = TaxAuditLog.sanitize_metadata({ "legacy_changes" => self.class.changes_of(row), "legacy_note" => row["metadata"] }.compact)
      redacted = redact_digit_runs(sanitized)
      @adjustments["audit_log_digit_runs_redacted"] += 1 unless redacted == sanitized
      redacted.merge("legacy_auditable_type" => row["auditable_type"].to_s.first(100))
    end

    def redact_digit_runs(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), redacted|
          key = key.to_s.gsub(DIGIT_RUN, REDACTED)
          key = (2..).lazy.map { |suffix| "#{key}_#{suffix}" }.find { |option| !redacted.key?(option) } if redacted.key?(key)
          redacted[key] = redact_digit_runs(item)
        end
      when Array then value.map { |item| redact_digit_runs(item) }
      when String then value.gsub(DIGIT_RUN, REDACTED)
      when Numeric then value.abs >= LONG_NUMBER || value.to_s.match?(DIGIT_RUN) ? REDACTED : value
      else value
      end
    end

    # Shared helpers.

    def template_for(table, row)
      @templates.fetch(Integer(row["operation_template_id"])) { fail_row!(table, row, "unmigrated operation template") }
    end

    # The Payroll login bound to a legacy staff reference, or nil (counted
    # when the legacy row named someone).
    def staff_id(legacy_id)
      return nil if legacy_id.nil?

      user_id = @staff.user_id(legacy_id)
      @adjustments["staff_references_unbound"] += 1 unless user_id
      user_id
    end

    # value, else the fallback (counted).
    def filled(value, fallback, adjustment)
      return value if value

      @adjustments[adjustment] += 1
      fallback
    end
  end
end
