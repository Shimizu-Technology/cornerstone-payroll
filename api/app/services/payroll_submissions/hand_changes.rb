# frozen_string_literal: true

module PayrollSubmissions
  # Deductions and direct deposit the client asked for. Nothing sets these up
  # from the client's answers: staff do it on the person's page and tick Done.
  # The tick is an Activity History entry, matched to what the change says, so
  # it stays when the client sends an update with the same change and comes off
  # when the change is different.
  class HandChanges
    KINDS = %w[deduction direct_deposit_addition].freeze
    DONE = "payroll_submission_periods#change_done"
    NOT_DONE = "payroll_submission_periods#change_not_done"

    def self.key(row)
      Digest::SHA256.hexdigest(row.slice("kind", "employee_id", "deduction_action", "description", "amount", "note").compact.sort.to_json)[0, 32]
    end

    # The latest tick for each key on this period, a raise's (Raises) included.
    def self.ticks(period)
      AuditLog.where(company_id: period.company_id, record_type: "payroll_submission_periods", record_id: period.id, action: [ DONE, NOT_DONE ])
        .includes(:user).oldest_first.index_by { |log| log.metadata["change_key"] }
    end

    def self.tick!(period, key:, done:, actor:, change:, employee:, request_context: {}, **details)
      Audit.record!(actor: actor, period: period, action: done ? DONE : NOT_DONE, request_context: request_context,
        metadata: { change_key: key, change: change, employee_id: employee[:id], employee_name: employee[:name], **details })
    end

    def initialize(period)
      @period = period
    end

    def rows
      changes = current_changes
      return [] if changes.empty?

      names = Employee.where(company_id: @period.company_id, id: changes.pluck("employee_id")).to_h { |employee| [ employee.id, employee.full_name ] }
      latest = self.class.ticks(@period)
      changes.map do |row|
        key = self.class.key(row)
        tick = latest[key] if latest[key]&.action == DONE
        row.slice("kind", "employee_id", "deduction_action", "description", "amount", "note").symbolize_keys.merge(
          key: key, label: ChangeRows.label_for(row["kind"]), employee_name: names[row["employee_id"]],
          done: tick.present?, done_by: tick&.user&.name || tick&.actor_name, done_at: tick&.created_at
        )
      end
    end

    # Called with the period locked (Actions#mark_change!). Pressing twice records it once.
    def mark!(key:, done:, actor:, request_context: {})
      row = rows.find { |change| change[:key] == key }
      raise Actions::Conflict, "The client changed this since the page loaded. Load it again and check the list." unless row
      return if row[:done] == done

      self.class.tick!(@period, key: key, done: done, actor: actor, change: row[:label], request_context: request_context,
        employee: { id: row[:employee_id], name: row[:employee_name] })
    end

    private

    def current_changes
      Array(@period.current_submission&.change_rows).select { |row| KINDS.include?(row["kind"]) }.uniq { |row| self.class.key(row) }
    end
  end
end
