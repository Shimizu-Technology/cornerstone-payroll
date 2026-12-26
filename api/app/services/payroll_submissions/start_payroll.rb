# frozen_string_literal: true

module PayrollSubmissions
  # "Start this payroll" from the client's files: the one regular pay run for
  # the period's dates, found or created once. It takes the same locks as the
  # other staff actions on the period (organization, company, period), so two
  # clicks, or two people, end with one run. More than one matching run is
  # refused: staff open the right one and use the files there.
  class StartPayroll
    class Refused < StandardError; end

    Result = Data.define(:pay_period, :created)

    def initialize(period:, actor:, catalog:, confirm_pay_date: false, expected_organization_id: nil)
      @period = period
      @actor = actor
      @catalog = catalog
      @confirm_pay_date = confirm_pay_date
      @expected_organization_id = expected_organization_id
    end

    def call
      PlatformEntitlements.with_portal_write_locks(@catalog.company, actor: @actor, expected_organization_id: @expected_organization_id) do
        @period.lock!
        raise Refused, "No files from the client yet." unless @period.current_submission

        linked = @period.pay_period
        next Result.new(pay_period: linked, created: false) if linked && linked.correction_status != "voided"

        matches = LinkPayPeriod.candidates(@period).order(:id).limit(2).to_a
        if matches.many?
          raise Refused, "More than one payroll has these dates. Open the right one and use the client's files there."
        end
        if matches.one?
          @period.update!(pay_period: matches.sole)
          next Result.new(pay_period: matches.sole, created: false)
        end

        run = create_run!
        @period.reload
        raise Refused, "The new payroll couldn't be linked to these files. Open it from Pay runs." unless @period.pay_period_id == run.id

        Audit.record!(actor: @actor, period: @period, action: "payroll_submission_periods#start_payroll",
          metadata: { pay_period_id: run.id, submission_id: @period.current_submission.id, pay_date: run.pay_date.iso8601 })
        Result.new(pay_period: run, created: true)
      end
    end

    private

    def create_run!
      pay_date = pay_date!
      if PayrollGoLiveGate.new(company: @catalog.company, pay_date: pay_date).comparison_only?
        raise Refused, "This client's payrolls are still comparison runs. Create this one from Pay runs."
      end

      run = PayPeriod.new(company_id: @period.company_id, start_date: @period.start_date, end_date: @period.end_date,
        pay_date: pay_date, status: "draft", cycle: "regular", run_purpose: "regular", run_purpose_source: "operator_selected",
        includes_base_salary: true, includes_recurring_items: true, created_by: @actor)
      guard = PaydayRule::PayPeriodGuard.prepare!(run, confirmed: @confirm_pay_date)
      run.save!
      guard.record_confirmation!(actor: @actor)
      AuditLog.record!(user: @actor, company_id: run.company_id, action: "pay_periods#create", record_type: "PayPeriod",
        record_id: run.id,
        metadata: { source: "client_files", payroll_submission_period_id: @period.id,
          start_date: run.start_date.iso8601, end_date: run.end_date.iso8601, pay_date: run.pay_date.iso8601 })
      run
    end

    def pay_date!
      entry = @catalog.resolve(@period.id)
      date = (entry && @catalog.pay_date_for(entry)) || @period.pay_date
      schedule = @period.company_pay_schedule || CompanyPaySchedule.for_date(@period.company_id, @period.start_date)
      date ||= PaydayRule.proposed_pay_date(schedule, @period.end_date) if schedule
      raise Refused, "This payday has no pay date yet. Create the payroll from Pay runs and choose its pay date." unless date

      date
    end
  end
end
