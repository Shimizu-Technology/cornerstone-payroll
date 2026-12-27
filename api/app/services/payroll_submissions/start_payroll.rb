# frozen_string_literal: true

module PayrollSubmissions
  # "Start this payroll" from the client's files: the one regular pay run for
  # the period's dates, found or created once. It takes the same locks as the
  # other staff actions on the period (organization, company, period), so two
  # clicks, or two people, end with one run. More than one matching run is
  # refused: staff open the right one and use the files there.
  class StartPayroll
    class Refused < StandardError; end

    # The payday needs a yes for this exact date. pay_date is the date the
    # person is asked about; their retry sends it back as confirmed_pay_date.
    class PayDateConfirmationRequired < Refused
      attr_reader :decision, :pay_date

      def initialize(message, decision:, pay_date:)
        super(message)
        @decision = decision
        @pay_date = pay_date
      end
    end

    Result = Data.define(:pay_period, :created)

    # recheck_access: called with the locked company before anything is
    # written, so access removed while the request waited is still refused.
    # confirmed_pay_date: the date the person saw and confirmed. It counts
    # only if the payday still works out to that same date.
    def initialize(period:, actor:, catalog:, confirmed_pay_date: nil, expected_organization_id: nil, recheck_access: nil)
      @recheck_access = recheck_access
      @period = period
      @actor = actor
      @catalog = catalog
      @confirmed_pay_date = confirmed_pay_date
      @expected_organization_id = expected_organization_id
    end

    def call
      PlatformEntitlements.with_portal_write_locks(@catalog.company, actor: @actor, expected_organization_id: @expected_organization_id) do |locks|
        @recheck_access&.call(locks.fetch(:company))
        @period.lock!
        raise Refused, "No files from the client yet." unless @period.current_submission
        # Practice copies make their payrolls from Pay runs, not from the client's files.
        raise Refused, PRACTICE_COPY if locks.fetch(:company).practice_copy?

        linked = @period.pay_period
        refuse_beside_voided!(linked) if linked&.correction_status == "voided"
        if linked
          refuse_other_match!(linked)
          next existing!(linked)
        end

        matches = LinkPayPeriod.candidates(@period).order(:id).limit(2).to_a
        raise Refused, MORE_THAN_ONE if matches.many?
        if matches.one?
          @period.update!(pay_period: matches.sole)
          next existing!(matches.sole)
        end

        # A void releases the files' link, so look by dates too.
        refuse_beside_voided!(nil)
        run = create_run!
        @period.reload
        # Refused inside the transaction, so the new run is rolled back too.
        raise Refused, NOT_LINKED unless @period.pay_period_id == run.id

        Audit.record!(actor: @actor, period: @period, action: "payroll_submission_periods#start_payroll",
          metadata: { pay_period_id: run.id, submission_id: @period.current_submission.id, pay_date: run.pay_date.iso8601,
            confirmed_pay_date: @confirmed_pay_date&.iso8601 }.compact)
        Result.new(pay_period: run, created: true)
      end
    end

    MORE_THAN_ONE = "More than one payroll has these dates. Open the right one and use the client's files there."
    PRACTICE_COPY = "This is a practice copy, so a payroll can't be started from the client's files here. " \
      "Create the payroll from Pay runs instead."
    NOT_LINKED = "No payroll was started: a new payroll for these dates couldn't be linked to these files. " \
      "Create it from Pay runs, then use the client's files there."

    private

    # Staff started this payroll on a run that already existed: recorded, so
    # the files' history says which run they went to.
    def existing!(run)
      Audit.record!(actor: @actor, period: @period, action: "payroll_submission_periods#start_payroll",
        metadata: { pay_period_id: run.id, submission_id: @period.current_submission.id, linked_existing: true })
      Result.new(pay_period: run, created: false)
    end

    # An automatic link follows dates. If another live run now has the same
    # dates, the files could belong to either, so staff choose. A link kept
    # by a source selection (files already picked on that run) stays.
    def refuse_other_match!(linked)
      return if LinkPayPeriod.retained_selection?(linked)
      return unless LinkPayPeriod.candidates(@period).where.not(id: linked.id).exists?

      raise Refused, MORE_THAN_ONE
    end

    # Never a second regular run beside a voided or replaced one.
    def refuse_beside_voided!(linked)
      found = VoidedDates.find(company_id: @period.company_id, start_date: @period.start_date, end_date: @period.end_date, linked: linked)
      raise Refused, found.message if found
    end

    def create_run!
      pay_date = pay_date!
      if PayrollGoLiveGate.new(company: @catalog.company, pay_date: pay_date).comparison_only?
        raise Refused, "This client's payrolls are still comparison runs. Create this one from Pay runs."
      end

      run = PayPeriod.new(company_id: @period.company_id, start_date: @period.start_date, end_date: @period.end_date,
        pay_date: pay_date, status: "draft", cycle: "regular", run_purpose: "regular", run_purpose_source: "operator_selected",
        includes_base_salary: true, includes_recurring_items: true, created_by: @actor)
      if @confirmed_pay_date && @confirmed_pay_date != pay_date
        raise PayDateConfirmationRequired.new("The payday for these dates is now #{pay_date.strftime('%b %-d, %Y')}, " \
          "not #{@confirmed_pay_date.strftime('%b %-d, %Y')} as you confirmed. Check it, then confirm again.",
          decision: nil, pay_date: pay_date)
      end
      guard = begin
        PaydayRule::PayPeriodGuard.prepare!(run, confirmed: @confirmed_pay_date == pay_date)
      rescue PaydayRule::PayPeriodGuard::ConfirmationRequired => error
        raise PayDateConfirmationRequired.new(error.message, decision: error.decision, pay_date: pay_date)
      end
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
