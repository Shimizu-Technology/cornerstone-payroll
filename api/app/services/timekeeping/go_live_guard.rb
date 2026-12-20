# frozen_string_literal: true

module Timekeeping
  # Time tracking go-live guard (timekeeping UX plan v2.1, P1-4).
  #
  # Once a worker has a clock subject, PayrollSourceFreshness checks native
  # time for every pay run that pays them. A run approved or committed before
  # time tracking existed has no commit seal, so its payments go on the
  # "unsealed" hold: no printing, reprints, mark printed, record as issued or
  # direct deposit confirmations, and nobody can clear it in the app. That
  # reaches every run type (regular, off-cycle, bonus, adjustment and the
  # rest), because subjects_scope finds workers through payroll items.
  #
  # Until the hold-rule fix ships (W-F, after the AIRE cutover), a real
  # company can't start time tracking while it has any approved or committed
  # run without a commit seal. That covers turning on the phone clock
  # (ModuleSwitch, the module switch screen, Tax cutover readiness) and an
  # external workforce history conversion, which creates clock subjects.
  # Demo companies and test workspaces are exempt.
  #
  # Read-only: it reads pay periods and commit seals and changes nothing.
  module GoLiveGuard
    RUN_STATUSES = %w[approved committed].freeze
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

    # Approved or committed runs with no commit seal, oldest pay date first.
    def unsealed_runs(company)
      sealed = PayrollSourceSeal.where(company_id: company.id, stage: "commit").select(:pay_period_id)
      PayPeriod.where(company_id: company.id, status: RUN_STATUSES).where.not(id: sealed).order(:pay_date, :id)
    end

    # The plain reason time tracking can't start for this company, or nil.
    def blocker(company)
      return unless applies_to?(company)

      runs = unsealed_runs(company).limit(LISTED_RUNS + 1).to_a
      return if runs.empty?

      total = runs.size > LISTED_RUNS ? unsealed_runs(company).count : runs.size
      listed = runs.first(LISTED_RUNS).map { |run| describe(run) }
      listed << "and #{total - LISTED_RUNS} more" if total > LISTED_RUNS
      "Time tracking can't start for this company yet. It has #{total} pay #{total == 1 ? 'run' : 'runs'} " \
        "approved or committed before time tracking existed: #{listed.join('; ')}. Starting time tracking now would " \
        "put #{total == 1 ? 'that run' : 'those runs'} on a payment hold: checks couldn't be printed, reprinted or " \
        "recorded as issued, and direct deposits couldn't be confirmed. This stays blocked until the fix for earlier " \
        "payroll ships (planned after the January payroll cutover)."
    end

    def describe(run)
      purpose = PURPOSE_LABELS.fetch(run.run_purpose, "payroll")
      state = run.status == "committed" ? "committed" : "approved, not committed"
      "#{purpose} paid #{run.pay_date&.strftime('%b %-d, %Y') || 'with no pay date'} (#{state})"
    end
  end
end
