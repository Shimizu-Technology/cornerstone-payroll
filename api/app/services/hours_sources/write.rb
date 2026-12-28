# frozen_string_literal: true

module HoursSources
  # All interactive hours writers call this inside their existing financial
  # transaction, with the company and pay run locked, before writing hours.
  class Write
    KEPT_SAVED_HOURS = "Kept the saved hours. The incoming row was skipped."
    WORKED_FIELDS = %w[hours_worked overtime_hours].freeze
    class Conflict < StandardError
      attr_reader :details

      def initialize(details)
        @details = details
        super("Choose which hours to use for #{details.fetch(:employee_name)}.")
      end
    end

    def self.source_for(item)
      return item.hours_source_key if item.hours_source_key.present?
      return unless WORKED_FIELDS.any? { |field| !item.public_send(field).to_d.zero? } ||
        item.wage_rate_hours.any? { |entry| !entry["regular_hours"].to_d.zero? || !entry["overtime_hours"].to_d.zero? }

      source = item.import_source
      if source == "mosa_revel" && item.imported_hours_snapshot&.values_at("regular_hours", "overtime_hours")&.all? { |hours| hours.to_d.zero? }
        return "manual"
      end
      return source.split(":").first(3).join(":") if source.to_s.start_with?("time_tracking:")
      return source if source == "timecard_ocr" || PayrollIntake::Registry.registered?(source)
      return "schedule_allocation" if item.timekeeping_source == "schedule"

      "manual"
    end

    def self.manual_change?(item, regular: nil, overtime: nil, allocations: nil)
      regular_changed = regular.present? && regular.to_d != item.hours_worked.to_d
      overtime_changed = overtime.present? && overtime.to_d != item.overtime_hours.to_d
      regular_changed || overtime_changed ||
        (allocations.present? && worked_allocations(allocations) != worked_allocations(item.wage_rate_hours))
    end

    # The regular and overtime hours a manual change would pay, for the
    # question that asks which hours to use: job hours added up when they are
    # sent, otherwise the typed hours beside whatever was not typed.
    def self.incoming_hours(item, regular: nil, overtime: nil, allocations: nil)
      if allocations.present?
        rows = Array(allocations).map { |entry| (entry.respond_to?(:to_unsafe_h) ? entry.to_unsafe_h : entry.to_h).stringify_keys }
        return { regular: rows.sum(BigDecimal("0")) { |row| row["regular_hours"].to_d },
                 overtime: rows.sum(BigDecimal("0")) { |row| row["overtime_hours"].to_d } }
      end

      { regular: (regular.presence || item.hours_worked).to_d, overtime: (overtime.presence || item.overtime_hours).to_d }
    end

    def self.worked_allocations(allocations)
      Array(allocations).filter_map do |entry|
        entry = entry.to_unsafe_h if entry.respond_to?(:to_unsafe_h)
        raise ArgumentError, "Wage-rate hours must contain objects" unless entry.is_a?(Hash)

        entry = entry.stringify_keys
        regular, overtime = entry.values_at("regular_hours", "overtime_hours").map(&:to_d)
        next if regular.zero? && overtime.zero?

        [ entry["employee_wage_rate_id"].to_s, entry["source_bucket_key"].to_s, regular, overtime ]
      end.sort
    end
    private_class_method :worked_allocations

    def self.keep_for_schedule!(item, source)
      item.custom_columns_data = item.custom_columns_data.to_h.merge("kept_hours_instead_of_schedule" => source)
    end

    def self.display_source(key)
      return if key.blank?

      key.start_with?("time_tracking:") ? Configuration.connection_key(key.split(":")[1]) : key
    end

    def self.label_for(key)
      Configuration.label(display_source(key))
    end

    def initialize(actor:, choices: {}, operation: nil)
      @actor = actor
      @choices = choices
      @operation = operation
    end

    NON_PAYABLE_PREVIEW_SOURCES = %w[native_clock native_clock_preview].freeze

    # Read-only preflight check: returns true when a valid "keep" choice is
    # already supplied for this item, so callers can omit skipped rows from
    # worksheet draft overlap prompts without mutating the item or auditing.
    def will_keep?(item, source:, can_keep: true, reviewed_replace: false, remember_keep: false)
      return false unless can_keep && item&.persisted?

      saved = self.class.source_for(item)
      return false if saved.nil? || saved == source
      return true if remember_keep && item.custom_columns_data.to_h["kept_hours_instead_of_schedule"] == saved
      return false if saved == "schedule_allocation" || reviewed_replace

      decision = @choices[item.employee_id.to_s]
      return false unless decision&.fetch("choice", nil) == "keep" && @actor

      token_data = [ item.company_id, item.pay_period_id, item.id, item.employee_id, item.updated_at.iso8601(6),
        saved, source, @actor.id, @operation ]
      verifier.verified(decision["token"]) == token_data
    end

    # Draft hours must have a single owner. A rejected choice raises outside
    # the transaction so an earlier employee write can never survive a retry.
    # incoming: the regular and overtime hours this write would use
    # (incoming_hours), shown beside the saved ones when the person must choose.
    def accept?(item, source:, can_keep: true, reviewed_replace: false, remember_keep: false, incoming: nil)
      if NON_PAYABLE_PREVIEW_SOURCES.include?(source.to_s)
        raise ArgumentError, "Preview-only native clock hours cannot be written to payable payroll items"
      end

      saved = item.persisted? ? self.class.source_for(item) : nil
      if saved.nil? || saved == source
        item.hours_source_key = source
        return true
      end

      if remember_keep && item.custom_columns_data.to_h["kept_hours_instead_of_schedule"] == saved
        return false
      end

      replacement_hold = if item.time_tracking_entry_allocations.exists? || item.time_tracking_manual_allocations.exists? ||
          item.pay_period.correction_run? || item.timekeeping_source == "correction_reference"
        "The saved hours have retained source evidence. Use payroll corrections to change those hours."
      elsif saved == Timekeeping::NativePayApply::SOURCE_KEY
        Timekeeping::NativePayApply::REPLACEMENT_HOLD
      end
      can_replace = replacement_hold.nil?
      # An earlier calculation can project hours from a schedule. Incoming
      # actual hours take precedence over that estimate without a choice.
      if saved == "schedule_allocation" && can_replace
        item.hours_source_key = source
        return true
      end

      token_data = [ item.company_id, item.pay_period_id, item.id, item.employee_id, item.updated_at.iso8601(6),
        saved, source, @actor&.id, @operation ]
      decision = @choices[item.employee_id.to_s]
      choice = decision&.fetch("choice", nil)
      allowed = (choice == "keep" && can_keep) || (choice == "replace" && can_replace)
      if reviewed_replace && can_replace
        choice = "replace"
      elsif !(allowed && @actor && verifier.verified(decision["token"]) == token_data)
        raise Conflict.new(
          employee_id: item.employee_id,
          employee_name: item.employee.full_name,
          saved_source: choice_label(item, saved, source),
          incoming_source: choice_label(item, source, saved),
          saved_regular_hours: item.hours_worked,
          saved_overtime_hours: item.overtime_hours,
          **(incoming ? { incoming_regular_hours: incoming[:regular], incoming_overtime_hours: incoming[:overtime] } : {}),
          can_keep: can_keep,
          keep_skips_row: !source.in?(%w[manual schedule_allocation]),
          can_replace: can_replace,
          replacement_hold: replacement_hold,
          token: verifier.generate(token_data, expires_in: 30.minutes)
        )
      end

      AuditLog.record!(
        user: @actor, company_id: item.company_id, organization_id: item.pay_period.company.organization_id,
        action: "payroll_hours.choose_source", event_category: "payroll",
        record_type: "PayrollItem", record_id: item.id, subject_name: item.employee.full_name,
        metadata: { pay_period_id: item.pay_period_id, employee_id: item.employee_id,
          saved_source: saved, incoming_source: source, choice: choice,
          saved_regular_hours: item.hours_worked.to_d.to_s("F"), saved_overtime_hours: item.overtime_hours.to_d.to_s("F") }
      ) if @actor
      if choice == "keep"
        self.class.keep_for_schedule!(item, saved) if remember_keep
        return false
      end

      item.custom_columns_data = item.custom_columns_data.to_h.except("kept_hours_instead_of_schedule")
      unless source == "manual"
        WORKED_FIELDS.each { |field| item.public_send("#{field}=", 0) }
        item.clear_wage_rate_hours!
        item.custom_columns_data = item.custom_columns_data.except(
          "client_change_evidence", "imported_hours", "mosa_imported_hours"
        )
      end
      item.hours_source_key = source
      true
    end

    private

    def choice_label(item, key, other_key)
      label = self.class.label_for(key)
      return label unless key.start_with?("time_tracking:") && label == self.class.label_for(other_key)

      id = key.split(":")[2]
      name = item.pay_period.company.time_tracking_sources.where(id: id).pick(:name)
      name.present? ? "#{label} · #{name}" : label
    end

    def verifier
      Rails.application.message_verifier("payroll_hours_source_choice")
    end
  end
end
