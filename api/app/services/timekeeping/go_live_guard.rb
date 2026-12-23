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
  # With PAYROLL_SOURCE_HOLD_RULE off, a real company can't start time
  # tracking, and can't give any worker their first clock subject, while it
  # has such a run. Checked when turning on the phone
  # clock (ModuleSwitch, the module switch screen, Tax cutover readiness), when
  # an external workforce history conversion runs, and right before every new
  # clock subject is inserted (#refuse_new_subject!: phone clock, kiosk,
  # assignments, schedule board, staff-assisted entry). Demo companies and test
  # workspaces are exempt.
  #
  # Read-only: it reads pay periods and seals, always uncached, and changes
  # nothing. With PAYROLL_SOURCE_HOLD_RULE off (the default), a committed run
  # needs its commit seal; an approved run needs the approval seal
  # PayrollSourceFreshness would check it against (#reference_seal:
  # Cornerstone's approval, or the client's once a required client approval is
  # recorded).
  #
  # W-F PR 4 (docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md
  # 5.4). With the setting on, #unsealed_runs lists only the runs the new rule
  # would actually hold or refuse to commit, and never a voided run. A company
  # with no native time then has none, so Phone clock can start while old
  # checks are still outstanding. Once the clock is on, a new subject skips
  # that list: the hold itself protects each run.
  #
  # Whatever the setting, a real company with AIRE time history (an
  # aire_services TimeTrackingSource, active or deactivated, or any external
  # workforce snapshot) can't start time tracking, get a new clock subject or
  # convert history until PayrollSourceFreshness.excludes_converted_history?
  # is true (W-F PR 5). A seal made before then would count converted AIRE
  # history and could never pass the last legacy close (design 2.5).
  module GoLiveGuard
    CODE = "earlier_payroll_unsealed"
    AIRE_CODE = "converted_history_not_excluded"
    # What a worker sees on their own surfaces (phone clock, leave requests,
    # work lines): never the company's payroll list.
    WORKER_MESSAGE = "Time tracking isn't ready for you yet. Please ask your manager."
    AIRE_MESSAGE = "Time tracking can't start for this company yet. Its earlier time records come from AIRE, and the " \
      "update that keeps them apart from new clock time hasn't shipped."
    # Shown on the switch screen, not a block (design 5.4).
    COVERED_DATES_WARNING = "Time clocked on dates already covered by a committed payroll will pause that payroll's " \
      "checks until an admin reviews it. Start on the first day of a pay period to avoid this."
    AIRE_SOURCE_TYPE = "aire_services"
    LISTED_RUNS = 5
    PURPOSE_LABELS = {
      "regular" => "regular payroll", "off_cycle_tips" => "off-cycle tips payroll", "bonus" => "bonus payroll",
      "commission" => "commission payroll", "correction" => "correction payroll", "final" => "final paycheck run",
      "adjustment" => "adjustment payroll"
    }.freeze
    HOLD_STATES = {
      "payroll_source_unconfirmed" => "committed, time needs an admin's review",
      "payroll_source_missing_seal" => "committed, saved time record missing"
    }.freeze

    module_function

    def applies_to?(company)
      company.present? && !company.demo? && !company.test_workspace?
    end

    def hold_rule_on?
      PayrollSourceFreshness.rule_on?
    end

    # The runs that keep time tracking from starting, oldest pay date first.
    # Setting off: approved or committed runs PayrollSourceFreshness would
    # treat as unsealed once a worker has a clock subject, as #1480 merged it.
    # Setting on: committed runs the new rule would hold that aren't
    # confirmed, and approved runs that couldn't commit under it. Never a
    # voided run.
    def unsealed_runs(company)
      unsealed_entries(company).map { |entry| entry[:run] }
    end

    # The same runs, each with the label the message and the switch screen
    # show for it: [{ run:, label: }], oldest pay date first. Every read,
    # labels included, happens once and uncached, so the message and the
    # linked runs can't disagree.
    def unsealed_entries(company)
      ActiveRecord::Base.uncached do
        pairs = hold_rule_on? ? held_runs_with_codes(company) : legacy_unsealed_runs(company).map { |run| [ run, nil ] }
        pairs.sort_by { |run, _code| [ run.pay_date || Date.new(1, 1, 1), run.id ] }
          .map { |run, code| { run: run, label: describe(run, hold_code: code) } }
      end
    end

    def legacy_unsealed_runs(company)
      sealed = PayrollSourceSeal.where(company_id: company.id, stage: "commit").select(:pay_period_id)
      committed = PayPeriod.where(company_id: company.id, status: "committed").where.not(id: sealed).to_a
      approved = PayPeriod.where(company_id: company.id, status: "approved").to_a
        .reject { |run| PayrollSourceFreshness.new(run).reference_seal }
      committed + approved
    end

    # Design 5.4, decided by PayrollSourceFreshness's own rule as if a worker
    # already had a clock subject: a committed run's hold code ignores
    # whether anyone in its scope has one yet.
    def held_runs(company)
      held_runs_with_codes(company).map(&:first)
    end

    # [[run, hold_code]]: a committed run carries the hold code the rule
    # decided it with, an approved run nil. Each run's code is computed once.
    def held_runs_with_codes(company)
      released = PayrollSourceSeal.where(company_id: company.id,
        stage: [ "commit", PayrollSourceFreshness::CONFIRMATION_STAGE ]).select(:pay_period_id)
      not_voided = PayPeriod.where(company_id: company.id).where("pay_periods.correction_status IS DISTINCT FROM ?", "voided")
      committed = not_voided.where(status: "committed").where.not(id: released).to_a
        .filter_map { |run| (code = freshness(run).missing_seal_hold_code) && [ run, code ] }
      approved = not_voided.where(status: "approved").to_a.select do |run|
        rule = freshness(run)
        next false if rule.reference_seal

        rule.paid_from_native_time? ||
          (!rule.pays_no_hours? && rule.native_time_in_window?(PayrollSourceFreshness.subjects_scope(run)))
      end
      committed + approved.map { |run| [ run, nil ] }
    end

    def freshness(run)
      PayrollSourceFreshness.new(run, hold_rule: "on")
    end

    # The plain reason time tracking can't start for this company, or nil.
    # The AIRE blocker comes first: no seal or confirmation lifts it.
    def blocker(company)
      blocking(company)&.last
    end

    # [code, message] for #blocker, or nil.
    def blocking(company)
      return unless applies_to?(company)

      aire = aire_history_blocker(company)
      return [ AIRE_CODE, aire ] if aire

      message = held_runs_blocker(company)
      [ CODE, message ] if message
    end

    # The earlier-payroll part of #blocker on its own, for readiness.
    def held_runs_blocker(company)
      return unless applies_to?(company)

      held_runs_message_for(unsealed_entries(company))
    end

    # entries: #unsealed_entries.
    def held_runs_message_for(entries)
      return if entries.empty?

      hold_rule_on? ? held_runs_message(entries) : legacy_message(entries)
    end

    # #blocking for the switch screen, with the runs it names so the screen
    # can link to each one, from one read: { code:, message:, runs: [{ id:, label: }] }.
    def blocking_details(company)
      return unless applies_to?(company)

      aire = aire_history_blocker(company)
      return { code: AIRE_CODE, message: aire, runs: [] } if aire

      entries = unsealed_entries(company)
      message = held_runs_message_for(entries)
      return unless message

      { code: CODE, message: message,
        runs: entries.first(LISTED_RUNS).map { |entry| { id: entry[:run].id, label: entry[:label] } } }
    end

    # The AIRE part of #blocker on its own (design 5.4). Applies with the
    # setting off too, and with the clock already on.
    def aire_history_blocker(company)
      return unless applies_to?(company)
      return if converted_history_excluded?

      AIRE_MESSAGE if aire_history?(company)
    end

    def aire_history?(company)
      ActiveRecord::Base.uncached do
        TimeTrackingSource.where(company_id: company.id, source_type: AIRE_SOURCE_TYPE).exists? ||
          ExternalWorkforceSnapshot.where(company_id: company.id).exists?
      end
    end

    # True only once W-F PR 5 defines PayrollSourceFreshness.excludes_converted_history?
    # and it says so. Until then the AIRE blocker stays, with nothing to flip.
    def converted_history_excluded?
      PayrollSourceFreshness.respond_to?(:excludes_converted_history?) &&
        PayrollSourceFreshness.excludes_converted_history? == true
    end

    # Call right before inserting a new clock subject (never when one already
    # exists), under the caller's company lock. Raises the caller's own
    # conflict error, so each surface answers 409: staff and managers get the
    # list of runs, a worker (audience: :worker) only WORKER_MESSAGE.
    def refuse_new_subject!(company, error_class:, audience: :staff)
      code, message = new_subject_blocking(company)
      return unless message

      raise error_class.new(code, audience == :worker ? WORKER_MESSAGE : message)
    end

    # #blocking for a new clock subject. With the setting on and the clock
    # already on, the earlier-payroll list is skipped: one held run would
    # otherwise stop a new hire's first clock-in, and the hold already
    # protects it. The AIRE blocker always applies.
    def new_subject_blocking(company)
      return unless applies_to?(company)

      aire = aire_history_blocker(company)
      return [ AIRE_CODE, aire ] if aire
      return if hold_rule_on? && clock_on?(company)

      message = held_runs_blocker(company)
      [ CODE, message ] if message
    end

    def new_subject_blocker(company)
      new_subject_blocking(company)&.last
    end

    def clock_on?(company)
      ActiveRecord::Base.uncached { ModuleSwitch.on?(company, ModuleSwitch::PHONE_CLOCK_KEY) }
    end

    # The switch-screen warning: a committed or approved run that covers
    # today or later (Guam), so time clocked from today could pause it.
    def covered_dates_warning(company)
      return if company.nil?

      today = PayrollBusinessClock.today
      covered = PayPeriod.where(company_id: company.id, status: %w[approved committed])
        .where("pay_periods.correction_status IS DISTINCT FROM ?", "voided")
        .where("pay_periods.end_date >= ?", today).exists?
      COVERED_DATES_WARNING if covered
    end

    def legacy_message(entries)
      total = entries.size
      "Time tracking can't start for this company yet. It has #{total} pay #{total == 1 ? 'run' : 'runs'} " \
        "approved or committed before time tracking existed: #{listed(entries)}. Starting time tracking now would " \
        "put #{total == 1 ? 'that run' : 'those runs'} on a payment hold: checks couldn't be printed, reprinted or " \
        "recorded as issued, and direct deposits couldn't be confirmed. This stays blocked until the fix for earlier " \
        "payroll ships (planned after the January payroll cutover)."
    end

    def held_runs_message(entries)
      total = entries.size
      "Time tracking can't start for this company yet. It has #{total} pay #{total == 1 ? 'run' : 'runs'} " \
        "to review first: #{listed(entries)}. Clock time on #{total == 1 ? 'its' : 'their'} dates is already recorded, " \
        "so a committed run's checks are paused until an admin reviews the time, and an approved run must be " \
        "unapproved, recalculated and approved again before it can be committed."
    end

    def listed(entries)
      total = entries.size
      names = entries.first(LISTED_RUNS).map { |entry| entry[:label] }
      names << "and #{total - LISTED_RUNS} more" if total > LISTED_RUNS
      names.join("; ")
    end

    # hold_code: the committed run's code from #held_runs_with_codes. Without
    # it (setting off) a committed run reads "committed".
    def describe(run, hold_code: nil)
      purpose = PURPOSE_LABELS.fetch(run.run_purpose, "payroll")
      "#{purpose} paid #{run.pay_date&.strftime('%b %-d, %Y') || 'with no pay date'} (#{state(run, hold_code: hold_code)})"
    end

    def state(run, hold_code: nil)
      if run.status != "committed" then hold_rule_on? ? "approved, can't be committed" : "approved, not committed"
      elsif run.voided? then "committed, voided"
      elsif hold_rule_on? then HOLD_STATES.fetch(hold_code.to_s, "committed")
      else "committed"
      end
    end
  end
end
