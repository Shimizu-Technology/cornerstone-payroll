# frozen_string_literal: true

module Timekeeping
  # Time tracking go-live guard (timekeeping UX plan v2.1, P1-4).
  #
  # Once a worker has a clock subject, PayrollSourceFreshness checks native
  # time for every pay run that pays them. A run approved or committed before
  # time tracking existed has no seal, so its payments go on the "unsealed"
  # hold (no printing, reprints, mark printed, record as issued or direct
  # deposit confirmations, and nobody can clear it in the app), or its commit
  # refuses. That reaches every run type (regular, off-cycle, bonus,
  # adjustment and the rest), because subjects_scope finds workers through
  # payroll items.
  #
  # Until the hold-rule fix ships (W-F, after the AIRE cutover), a real
  # company can't start time tracking, and can't give any worker their first
  # clock subject, while it has such a run. Checked when turning on the phone
  # clock (ModuleSwitch, the module switch screen, Tax cutover readiness), when
  # an external workforce history conversion runs, and right before every new
  # clock subject is inserted (#refuse_new_subject!: phone clock, kiosk,
  # assignments, schedule board, staff-assisted entry). Demo companies and test
  # workspaces are exempt.
  #
  # Read-only: it reads pay periods and seals, always uncached, and changes
  # nothing. A committed run needs its commit seal; an approved run needs the
  # approval seal PayrollSourceFreshness would check it against
  # (#reference_seal: Cornerstone's approval, or the client's once a required
  # client approval is recorded).
  module GoLiveGuard
    CODE = "earlier_payroll_unsealed"
    # What a worker sees on their own surfaces (phone clock, leave requests,
    # work lines): never the company's payroll list.
    WORKER_MESSAGE = "Time tracking isn't ready for you yet. Please ask your manager."
    LISTED_RUNS = 5
    PURPOSE_LABELS = {
      "regular" => "regular payroll", "off_cycle_tips" => "off-cycle tips payroll", "bonus" => "bonus payroll",
      "commission" => "commission payroll", "correction" => "correction payroll", "final" => "final paycheck run",
      "adjustment" => "adjustment payroll"
    }.freeze

    module_function

    def applies_to?(company)
      company.present? && !company.demo? && !company.test_workspace?
    end

    # Approved or committed runs PayrollSourceFreshness would treat as
    # unsealed once a worker has a clock subject, oldest pay date first.
    def unsealed_runs(company)
      ActiveRecord::Base.uncached do
        sealed = PayrollSourceSeal.where(company_id: company.id, stage: "commit").select(:pay_period_id)
        committed = PayPeriod.where(company_id: company.id, status: "committed").where.not(id: sealed).to_a
        approved = PayPeriod.where(company_id: company.id, status: "approved").to_a
          .reject { |run| PayrollSourceFreshness.new(run).reference_seal }
        (committed + approved).sort_by { |run| [ run.pay_date || Date.new(1, 1, 1), run.id ] }
      end
    end

    # The plain reason time tracking can't start for this company, or nil.
    def blocker(company)
      return unless applies_to?(company)

      runs = unsealed_runs(company)
      return if runs.empty?

      total = runs.size
      listed = runs.first(LISTED_RUNS).map { |run| describe(run) }
      listed << "and #{total - LISTED_RUNS} more" if total > LISTED_RUNS
      "Time tracking can't start for this company yet. It has #{total} pay #{total == 1 ? 'run' : 'runs'} " \
        "approved or committed before time tracking existed: #{listed.join('; ')}. Starting time tracking now would " \
        "put #{total == 1 ? 'that run' : 'those runs'} on a payment hold: checks couldn't be printed, reprinted or " \
        "recorded as issued, and direct deposits couldn't be confirmed. This stays blocked until the fix for earlier " \
        "payroll ships (planned after the January payroll cutover)."
    end

    # Call right before inserting a new clock subject (never when one already
    # exists), under the caller's company lock. Raises the caller's own
    # conflict error, so each surface answers 409: staff and managers get the
    # list of runs, a worker (audience: :worker) only WORKER_MESSAGE.
    def refuse_new_subject!(company, error_class:, audience: :staff)
      message = blocker(company)
      return unless message

      raise error_class.new(CODE, audience == :worker ? WORKER_MESSAGE : message)
    end

    def describe(run)
      purpose = PURPOSE_LABELS.fetch(run.run_purpose, "payroll")
      state = if run.status != "committed" then "approved, not committed"
      elsif run.voided? then "committed, voided"
      else "committed"
      end
      "#{purpose} paid #{run.pay_date&.strftime('%b %-d, %Y') || 'with no pay date'} (#{state})"
    end
  end
end
