# frozen_string_literal: true

module LoanSchedules
  # One computed scheduled-loan line, before it is saved as a
  # PayrollItemLoanScheduleLine (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md
  # §3.2, §5.2). Commit step 1 compares a fresh Line with the saved row.
  class Line < Struct.new(
    :employee_loan_id, :slot_status, :blocked_reason, :slot_basis, :slot_month, :payday_position, :month_paydays,
    :company_pay_schedule_id, :decision_id, :switch_activation_id, :scheduled_amount, :missed, :missed_amount,
    :carried_in, :carried_from, :target, :balance_capped,
    keyword_init: true
  )
    # The fields that must match at approve and commit (§5.5 step 1).
    COMPARED = %i[
      slot_status blocked_reason slot_month slot_basis decision_id scheduled_amount missed missed_amount carried_in
      carried_from target switch_activation_id
    ].freeze

    def self.from_record(record)
      new(**members.index_with { |member| record.public_send(member) })
    end

    def covered_missed
      Array(missed).select { |entry| entry["covered"] }
    end

    def scheduled? = slot_status == "scheduled"
    def collect_only? = slot_status == "collect_only"
    def blocked? = slot_status == "blocked"
    def needs_review? = slot_status == "needs_review"

    # The schedule setting §5.5 step 1 compares: the payday-defining columns
    # (§2) of the schedule row the calendar used, not the row id, so an
    # offset change makes the line stale and a deadline-only edit (a new row
    # with the same paydays) doesn't.
    def payday_setting
      return if company_pay_schedule_id.nil?

      CompanyPaySchedule.where(id: company_pay_schedule_id).pick(*MonthPaydays::PAYDAY_COLUMNS)&.map(&:to_s)
    end

    def comparable
      compared_fields.merge(payday_setting: payday_setting)
    end

    def record_attributes
      to_h
    end

    private

    def compared_fields
      COMPARED.index_with do |field|
        value = public_send(field)
        case field
        when :scheduled_amount, :missed_amount, :carried_in, :target then format("%.2f", value.to_d)
        when :slot_month then value&.to_date&.iso8601
        when :missed
          Array(value).map do |entry|
            entry = entry.stringify_keys
            { "month" => entry["month"].to_s, "slot_pay_date" => entry["slot_pay_date"].to_s,
              "amount" => format("%.2f", entry["amount"].to_d), "covered" => entry["covered"] == true,
              "decision_id" => entry["decision_id"]&.to_i }
          end
        when :carried_from
          Array(value).map { |entry| { "pay_date" => entry.stringify_keys["pay_date"].to_s, "amount" => format("%.2f", entry.stringify_keys["amount"].to_d) } }
        else value
        end
      end
    end
  end
end
