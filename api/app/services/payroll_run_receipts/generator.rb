# frozen_string_literal: true

module PayrollRunReceipts
  # Atomically builds and persists an immutable Commit & Approval Receipt for a
  # committed regular, off-cycle, or corrective paycheck pay period. Totals match
  # PayrollFinalRecordService (including signed net pay and non_disbursed_adjustment
  # for negative corrective clawbacks).
  class Generator
    SCHEMA_VERSION = "v1"

    def self.create!(pay_period:, run_kind:, issued_at: Time.current, lock_company: false, enqueue_staff_notification: false)
      new(
        pay_period: pay_period,
        run_kind: run_kind,
        issued_at: issued_at,
        lock_company: lock_company,
        enqueue_staff_notification: enqueue_staff_notification
      ).create!
    end

    def initialize(pay_period:, run_kind:, issued_at: Time.current, lock_company: false, enqueue_staff_notification: false)
      @pay_period = pay_period
      @run_kind = run_kind.to_s
      @issued_at = issued_at || Time.current
      @lock_company = lock_company
      @enqueue_staff_notification = ActiveModel::Type::Boolean.new.cast(enqueue_staff_notification) == true
    end

    def create!
      raise ArgumentError, "Pay period must be committed before issuing a receipt" unless pay_period.committed?
      raise ArgumentError, "Invalid run_kind: #{run_kind}" unless PayrollRunReceipt::RUN_KINDS.include?(run_kind)

      if lock_company
        PayrollRunReceipt.transaction { persist_receipt! }
      else
        persist_receipt!
      end
    end

    private

    attr_reader :pay_period, :run_kind, :issued_at, :lock_company

    def persist_receipt!
      Company.lock.find(pay_period.company_id) if lock_company

      review = approved_review_package
      receipt_number = allocate_receipt_number!
      snapshot = build_snapshot(review: review)
      staff_notification_plan = @enqueue_staff_notification ? PortalNotifications::Recipients.commit_receipt_staff_plan(company) : {}

      PayrollRunReceipt.create!(
        company_id: pay_period.company_id,
        pay_period_id: pay_period.id,
        receipt_number: receipt_number,
        run_kind: run_kind,
        review_revision: review&.revision,
        review_calculation_checksum: review&.calculation_checksum,
        snapshot: snapshot,
        enqueue_staff_notification: @enqueue_staff_notification,
        staff_notification_plan: staff_notification_plan,
        issued_at: issued_at
      )
    end

    def company
      @company ||= pay_period.company
    end

    def items
      @items ||= pay_period.payroll_items.financially_reportable.reportable.includes(
        :employee,
        :payroll_item_field_entries,
        payroll_item_deductions: :deduction_type
      ).order(:employee_id, :id).to_a
    end

    def approved_review_package
      pay_period.payroll_review_packages.current.where(status: "approved")
        .includes(:generated_by, :approved_by, :approval_recorded_by)
        .order(revision: :desc)
        .first
    end

    def allocate_receipt_number!
      year = PayrollBusinessClock.date_for(issued_at).year
      prefix = "RCP-#{year}-"
      quoted_prefix = ActiveRecord::Base.connection.quote(prefix)
      quoted_like = ActiveRecord::Base.connection.quote("#{prefix}%")
      sql = <<~SQL.squish
        SELECT COALESCE(
          MAX(
            CASE
              WHEN SUBSTRING(receipt_number FROM LENGTH(#{quoted_prefix}) + 1) ~ '^[0-9]+$'
              THEN SUBSTRING(receipt_number FROM LENGTH(#{quoted_prefix}) + 1)::bigint
              ELSE 0
            END
          ),
          0
        )
        FROM payroll_run_receipts
        WHERE company_id = #{pay_period.company_id.to_i}
          AND receipt_number LIKE #{quoted_like}
      SQL
      next_seq = ActiveRecord::Base.connection.select_value(sql).to_i + 1
      format("%s%04d", prefix, next_seq)
    end

    def build_snapshot(review:)
      actor_ids = [ pay_period.calculated_by_id, pay_period.approved_by_id, pay_period.committed_by_id ].compact.uniq
      actors = actor_ids.any? ? User.where(id: actor_ids).index_by(&:id) : {}

      {
        "schema_version" => SCHEMA_VERSION,
        "company" => {
          "id" => company.id,
          "name" => company.name,
          "demo" => company.demo?
        },
        "pay_period" => {
          "id" => pay_period.id,
          "start_date" => pay_period.start_date.iso8601,
          "end_date" => pay_period.end_date.iso8601,
          "pay_date" => pay_period.pay_date.iso8601,
          "cycle" => pay_period.cycle,
          "run_purpose" => pay_period.run_purpose,
          "corrects_pay_period_id" => pay_period.corrects_pay_period_id
        },
        "totals" => build_totals,
        "lifecycle" => build_lifecycle(actors: actors, review: review)
      }
    end

    def build_totals
      gross = sum_items(&:gross_pay)
      non_taxable = sum_items { |item| non_taxable_pay(item) }
      emp_taxes = sum_items { |item| employee_taxes(item) }
      tips_out = sum_items(&:tips_paid_out)
      loans = sum_items { |item| employee_loan_repayments(item) }
      other_deductions = sum_items(&:total_deductions) - emp_taxes - tips_out - loans
      net = sum_items(&:net_pay)

      payable_items = items.select { |item| item.net_pay.to_d.positive? }
      dd_items = payable_items.select { |item| item.effective_payment_delivery_method == "direct_deposit" }
      check_items = payable_items - dd_items

      check_total = check_items.sum(0.to_d) { |item| item.net_pay.to_d }
      dd_total = dd_items.sum(0.to_d) { |item| item.net_pay.to_d }
      non_disbursed = net - check_total - dd_total

      er_taxes = sum_items { |item| employer_taxes(item) }
      er_contributions = sum_items { |item| employer_contributions(item) }
      total_cost = gross + non_taxable + er_taxes + er_contributions

      {
        "paycheck_count" => items.length,
        "gross_pay" => money(gross),
        "non_taxable_pay" => money(non_taxable),
        "employee_taxes" => money(emp_taxes),
        "other_employee_deductions" => money(other_deductions),
        "loan_repayments" => money(loans),
        "tips_paid_out" => money(tips_out),
        "net_pay" => money(net),
        "check_count" => check_items.length,
        "check_disbursement_total" => money(check_total),
        "direct_deposit_count" => dd_items.length,
        "direct_deposit_disbursement_total" => money(dd_total),
        "non_disbursed_adjustment" => money(non_disbursed),
        "employer_taxes" => money(er_taxes),
        "employer_contributions" => money(er_contributions),
        "total_payroll_cost" => money(total_cost)
      }
    end

    def build_lifecycle(actors:, review:)
      committed_time = pay_period.committed_at || issued_at
      {
        "calculated" => {
          "actor_id" => pay_period.calculated_by_id,
          "actor_name" => actors[pay_period.calculated_by_id]&.name,
          "at" => pay_period.calculated_at&.utc&.iso8601,
          "at_chst" => PayrollRunReceipt.format_chst(pay_period.calculated_at)
        },
        "staff_approved" => {
          "actor_id" => pay_period.approved_by_id,
          "actor_name" => actors[pay_period.approved_by_id]&.name,
          "at" => pay_period.approved_at&.utc&.iso8601,
          "at_chst" => PayrollRunReceipt.format_chst(pay_period.approved_at)
        },
        "client_approved" => {
          "required" => pay_period.client_payroll_approval_required?,
          "approval_method" => review&.approval_method.presence || "not_required",
          "review_package_id" => review&.id,
          "review_revision" => review&.revision,
          "review_calculation_checksum" => review&.calculation_checksum,
          "generated_by_id" => review&.generated_by_id,
          "generated_by_name" => review&.generated_by&.name,
          "generated_at" => review&.generated_at&.utc&.iso8601,
          "generated_at_chst" => PayrollRunReceipt.format_chst(review&.generated_at),
          "approved_by_id" => review&.approved_by_id,
          "approved_by_name" => review&.approved_by&.name,
          "approval_recorded_by_id" => review&.approval_recorded_by_id,
          "approval_recorded_by_name" => review&.approval_recorded_by&.name,
          "override_reason" => review&.override_reason,
          "approval_notes" => review&.approval_notes,
          "approval_evidence_reference" => review&.approval_evidence_reference,
          "at" => review&.approved_at&.utc&.iso8601,
          "at_chst" => PayrollRunReceipt.format_chst(review&.approved_at)
        },
        "committed" => {
          "actor_id" => pay_period.committed_by_id,
          "actor_name" => actors[pay_period.committed_by_id]&.name,
          "at" => committed_time&.utc&.iso8601,
          "at_chst" => PayrollRunReceipt.format_chst(committed_time)
        }
      }
    end

    def employee_taxes(item)
      item.withholding_tax.to_d + item.additional_withholding.to_d + item.social_security_tax.to_d + item.medicare_tax.to_d
    end

    def employer_taxes(item)
      item.employer_social_security_tax.to_d + item.employer_medicare_tax.to_d
    end

    def employer_contributions(item)
      PayrollEmployerContributions.total(item)
    end

    def employee_loan_repayments(item)
      deductions = item.payroll_item_deductions.select do |deduction|
        deduction.post_tax? && (deduction.employee_loan_id.present? || deduction.deduction_type&.loan?)
      end
      return item.loan_deduction.to_d + deductions.sum(0.to_d) { |deduction| deduction.amount.to_d } if deductions.any?

      item.loan_deduction.to_d.nonzero? || item.loan_payment.to_d
    end

    def non_taxable_pay(item)
      return item.net_pay.to_d - item.gross_pay.to_d + item.total_deductions.to_d if item.correction_entry?

      item.non_taxable_pay.to_d + item.non_taxable_payroll_adjustments_total.to_d + item.non_taxable_payroll_field_entries_total.to_d
    end

    def sum_items(&)
      items.sum(0.to_d) { |item| yield(item).to_d }
    end

    def money(value)
      rounded = value.to_d.round(2)
      rounded = 0.to_d if rounded.zero?
      format("%.2f", rounded)
    end
  end
end
