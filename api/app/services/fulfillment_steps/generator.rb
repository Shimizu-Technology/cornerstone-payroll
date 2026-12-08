# frozen_string_literal: true

module FulfillmentSteps
  # Creates the four post-commit fulfillment steps of one committed pay run.
  #
  # generate! runs inside the commit, corrective paycheck and initialize
  # transactions, which already hold the canonical lock chain
  # (ModuleSwitch.with_open_locks: Organization -> Company -> sorted open
  # CompanyModuleSwitch rows FOR SHARE -> PayPeriod). The caller passes the
  # activations it locked; nothing is generated unless payroll.firm_ops is
  # among them, so a concurrent switch-off waits for this transaction.
  #
  # Defaults come from CloseoutChecklists::FulfillmentStepDefaultsResolver
  # (company row, then organization, then platform). A default assignee who
  # has lost access is dropped, never blocking the commit. A repeat call adds
  # only missing steps and never touches existing ones, whatever their status.
  class Generator
    UNIQUE_INDEX = :idx_pay_period_fulfillment_steps_key
    PAYROLL_CHECK_STEPS = %w[prep_payroll_checks deliver_payroll_checks].freeze
    TAX_CHECK_STEPS = %w[prep_tax_checks drop_tax_checks].freeze
    TAX_CHECK_TYPES = %w[tax_deposit grt w1_balance swica].freeze

    class << self
      def generate!(pay_period:, company:, activations:, actor: nil)
        return [] unless activations.key?(ModuleSwitch::FIRM_OPS_KEY)
        return [] unless pay_period.committed? && !pay_period.voided?

        new(pay_period: pay_period, company: company, actor: actor).generate!
      end
    end

    def initialize(pay_period:, company:, actor:)
      @pay_period = pay_period
      @company = company
      @actor = actor
    end

    def generate!
      plans = plan_steps
      # A corrective paycheck with no paper check and no tax check has no
      # fulfillment work, so it gets no steps at all.
      return [] if corrective? && plans.all? { |plan| plan[:status] == "not_applicable" }

      now = Time.current
      rows = plans.map do |plan|
        plan.merge(company_id: company.id, pay_period_id: pay_period.id, created_at: now, updated_at: now)
      end
      inserted = PayPeriodFulfillmentStep.insert_all(rows, unique_by: UNIQUE_INDEX, returning: %w[id step_key status])
      return [] if inserted.rows.empty?

      warnings = plans.to_h { |plan| [ plan[:step_key], plan[:calendar_warning] ] }
      PayPeriodFulfillmentStepEvent.insert_all!(inserted.rows.map do |id, step_key, status|
        {
          company_id: company.id, pay_period_fulfillment_step_id: id, actor_id: actor&.id, event_type: "generated",
          to_status: status, note: warnings.fetch(step_key), occurred_at: now, created_at: now, updated_at: now
        }
      end)
      step_keys = inserted.rows.map { |row| row[1] }
      record_audit!(step_keys)
      step_keys
    end

    private

    attr_reader :pay_period, :company, :actor

    def plan_steps
      CloseoutChecklists::FulfillmentStepDefaultsResolver.call(company).map do |defaults|
        step_key = defaults.fetch("step_key")
        applicable = defaults.fetch("enabled") && applicable?(step_key)
        due = applicable ? due_date(defaults.fetch("due_offset_days_from_payday")) : DueDateCalculator::Result.new(due_on: nil, warnings: [])
        {
          step_key: step_key,
          position: PayPeriodFulfillmentStep::POSITIONS.fetch(step_key),
          status: applicable ? "not_started" : "not_applicable",
          assigned_to_id: applicable ? active_assignee_id(defaults["default_assignee_id"]) : nil,
          due_on: due.due_on,
          proof_required: defaults.fetch("proof_required"),
          calendar_warning: due.warnings.join(" ").presence
        }
      end
    end

    def applicable?(step_key)
      return paper_checks? if PAYROLL_CHECK_STEPS.include?(step_key)
      return tax_checks? if corrective? && TAX_CHECK_STEPS.include?(step_key)

      true
    end

    def corrective?
      pay_period.supplemental?
    end

    def due_date(offset)
      DueDateCalculator.call(pay_date: pay_period.pay_date, end_date: pay_period.end_date, offset: offset)
    end

    # Checked freshly for each run: no memoized user and no home-company
    # fallback once explicit assignments exist.
    def active_assignee_id(user_id)
      return nil if user_id.blank?

      CompanyStaffAccess.active_staff_for_company?(user_id: user_id, company: company) ? user_id : nil
    end

    # A positive, non-voided paper paycheck on this run. A committed item with
    # no recorded delivery method is paid by paper check.
    def paper_checks?
      return @paper_checks if defined?(@paper_checks)

      @paper_checks = PayrollItem.where(company_id: company.id, pay_period_id: pay_period.id)
        .financially_reportable.not_voided
        .where("net_pay > 0")
        .where("COALESCE(NULLIF(payment_delivery_method, ''), 'paper_check') = 'paper_check'")
        .exists?
    end

    # A live tax or FIT deposit check linked to this run.
    def tax_checks?
      return @tax_checks if defined?(@tax_checks)

      @tax_checks = NonEmployeeCheck.active.where(company_id: company.id, pay_period_id: pay_period.id)
        .where("check_type IN (:types) OR auto_generated_type = :fit", types: TAX_CHECK_TYPES,
          fit: NonEmployeeCheck::AUTO_GENERATED_TYPES.fetch(:fit_deposit))
        .exists?
    end

    def record_audit!(step_keys)
      AuditLog.record!(
        user: actor,
        actor: actor ? nil : AuditActor.operator("Pay run fulfillment steps"),
        organization_id: company.organization_id,
        company_id: company.id,
        action: "pay_period_fulfillment_steps#generated",
        record_type: "PayPeriod",
        record_id: pay_period.id,
        event_category: "configuration",
        metadata: { "pay_period_id" => pay_period.id, "step_keys" => step_keys }
      )
    end
  end
end
