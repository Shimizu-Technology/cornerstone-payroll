# frozen_string_literal: true

module CertifiedPayroll
  # G5 and G6 for one employee-workweek (docs/certified-payroll/
  # CALCULATION_DESIGN.md §5.2), evaluated whenever the week has certified
  # evidence, whatever the switch state.
  #
  # Paycheck chains: an original paycheck on a financially included run plus
  # its active supplemental corrections (signed deltas) count as one. Orphan
  # supplementals (their original's run was voided) are netted per original
  # and floored at 0. A run holding entries but no paycheck counts its entries
  # while they will delegate.
  #
  # Each chain contributes once, by what it pays. A chain that delegates
  # (certified lines or the marker, or entries on an uncommitted run while the
  # switch is open and the company entitled) contributes its certified hours
  # in the week: current entries on editable runs, frozen lines on committed
  # ones. Every other chain contributes its regular and overtime hours,
  # floored at 0, toward every workweek its pay period overlaps (fail closed).
  #
  # G5 (CP-1.3b, CALCULATION_DESIGN.md §11.6): a week with overtime (certified
  # plus ordinary hours past the weekly threshold, or a day past a daily
  # threshold) passes only when all of its hours are on one paycheck that
  # delegates, because only then did the certified calculation split the
  # hours and pay the premium. Thresholds come from OvertimeAllocation: the
  # lowest of 40, the company workweek policy and the rule sets of the regimes
  # on the week's covered lines. Such a week also blocks when a bonus or other
  # regular-rate addition sits on another paycheck in that week, or when the
  # certified paycheck carries a recurring payroll field, since neither is in
  # the regular rate the calculation used. G6: a week with covered certified
  # hours is paid on exactly one member. A chain below zero blocks on its own.
  class OvertimeWeek
    ZERO = BigDecimal("0")
    STATUTORY = BigDecimal("40")
    BLOCKED = "Overtime on certified payroll is paid only when all of the week's hours are certified hours on one payroll, " \
      "so this payroll can't be approved."
    # negative: a regular or overtime component below zero after netting.
    # days: certified hours by work date, for a daily threshold.
    # delegates: paid (or to be paid) from certified hours. item: the original
    # paycheck, nil for orphan supplementals and runs with no paycheck.
    Member = Data.define(:run, :hours, :certified_hours, :covered, :negative, :days, :delegates, :item)

    def self.weeks_overlapping(run)
      (run.start_date..run.end_date).map { |date| week_start(run, date) }.uniq.sort
    end

    def self.week_start(run, date)
      date - ((date.wday - TimeEntries.workweek_for(run, date).fetch(:start_weekday)) % 7)
    end

    def initialize(company:, employee_id:, week_start:, switch_on:)
      @company = company
      @employee_id = employee_id
      @week = week_start
      # The full 7 days is safe even for a workweek-change week: boundary_message checks @week - 6..@week_end and
      # blocks certified hours in any week a change touches.
      @week_end = week_start + 6
      @switch_on = switch_on
    end

    def problem
      return unless evidence?

      negative_message || boundary_message || overtime_message || g6_message
    end

    private

    def included_runs
      FinalGate.included_runs(@company.id)
    end

    def overlapping_runs
      @overlapping_runs ||= included_runs.where("start_date <= ? AND end_date >= ?", @week_end, @week).to_a
    end

    def lineage_runs
      @lineage_runs ||= overlapping_runs.select { |run| run.correction_status == "correction" }
        .select { |run| Lineage.certified_employee_ids(run).include?(@employee_id) }
    end

    def entries
      # By work date in the current workweek, the same definition WeeklyCalculation uses.
      @entries ||= CertifiedPayrollTimeEntry.where(company_id: @company.id, employee_id: @employee_id, work_date: @week..@week_end,
        pay_period_id: included_runs.select(:id)).includes(:project, :pay_period).to_a
    end

    # Entries pay (or will) only on an uncommitted run while the switch is
    # open, or on a certified correction run (§5.2 certified evidence).
    def live_entries(run_id)
      run = overlapping_runs.find { |candidate| candidate.id == run_id } || PayPeriod.find(run_id)
      return [] unless run.committed_at.nil? && !run.committed? && (@switch_on || lineage_runs.include?(run))

      entries.select { |entry| entry.pay_period_id == run_id }
    end

    def frozen_lines
      @frozen_lines ||= PayrollItemCertifiedLine.joins(:payroll_item)
        .where(company_id: @company.id, employee_id: @employee_id, work_date: @week..@week_end)
        .where(payroll_items: { payroll_reversed_at: nil, pay_period_id: included_runs.select(:id) }).to_a
    end

    def items
      @items ||= PayrollItem.where(company_id: @company.id, employee_id: @employee_id, payroll_reversed_at: nil,
        pay_period_id: overlapping_runs.map(&:id)).to_a
    end

    def evidence?
      entries.any? { |entry| live_entries(entry.pay_period_id).include?(entry) } || frozen_lines.any? ||
        items.any? { |item| item.certified_calculated_at.present? || item.calculation_context_snapshot.to_h.key?(PaycheckCalculation::CONTEXT_KEY) } ||
        lineage_runs.any?
    end

    def originals
      @originals ||= items.select { |item| item.correction_for_payroll_item_id.nil? }
    end

    def supplementals_of(original)
      PayrollItem.where(correction_for_payroll_item_id: original.id, payroll_reversed_at: nil, pay_period_id: included_runs.select(:id)).to_a
    end

    def run_of(item)
      overlapping_runs.find { |run| run.id == item.pay_period_id } || PayPeriod.find(item.pay_period_id)
    end

    def delegates?(item)
      run = run_of(item)
      PayrollItemCertifiedLine.where(payroll_item_id: item.id).exists? || item.certified_calculated_at.present? ||
        (run.committed_at.nil? && !run.committed? && live_entries(run.id).any?)
    end

    # What a delegating paycheck pays in this week, as [work_date, hours] pairs:
    # current entries on an uncommitted run while they count; otherwise (a
    # committed run, or the switch turned off before commit) its saved lines,
    # so a certified paycheck never reads as 0 hours (review round 1, Gemini 1).
    def certified_days_of(item)
      run = run_of(item)
      live = run.committed_at.nil? && !run.committed? ? live_entries(run.id) : []
      return live.map { |entry| [ entry.work_date, entry.hours_worked.to_d ] } if live.any?

      frozen_lines.select { |line| line.payroll_item_id == item.id }.map { |line| [ line.work_date, line.hours_worked.to_d ] }
    end

    # [regular, overtime, negative] for one paycheck. An original with
    # buckets sums each bucket's regular and overtime hours floored at 0, and
    # any bucket below 0 is negative on its own, so a negative bucket never
    # offsets another (review round 2, Gemini). Otherwise the scalar fields;
    # a supplemental holds signed deltas, netted across its chain.
    def worked_parts(item)
      if item.correction_for_payroll_item_id.nil? && item.wage_rate_hours.present?
        parts = item.wage_rate_hours.map { |entry| [ BigDecimal(entry["regular_hours"].to_s), BigDecimal(entry["overtime_hours"].to_s) ] }
        [ parts.sum(ZERO) { |regular, _| [ regular, ZERO ].max }, parts.sum(ZERO) { |_, overtime| [ overtime, ZERO ].max },
          parts.flatten.any?(&:negative?) ]
      else
        [ BigDecimal(item.hours_worked.to_s), BigDecimal(item.overtime_hours.to_s), false ]
      end
    end

    # Regular and overtime are netted separately across a chain and floored
    # separately, so negative regular hours never offset overtime or another
    # paycheck's hours (§5.2, review round 1, GPT 3).
    def ordinary_member(run, items)
      parts = items.map { |item| worked_parts(item) }
      regular = parts.sum(ZERO) { |part| part[0] }
      overtime = parts.sum(ZERO) { |part| part[1] }
      Member.new(run: run, hours: [ regular, ZERO ].max + [ overtime, ZERO ].max, certified_hours: ZERO, covered: false,
        negative: regular.negative? || overtime.negative? || parts.any? { |part| part[2] }, days: {}, delegates: false,
        item: items.first.correction_for_payroll_item_id.nil? ? items.first : nil)
    end

    def days_hash(pairs)
      pairs.each_with_object(Hash.new(ZERO)) { |(date, hours), sums| sums[date] += hours }
    end

    def covered_entries?(list)
      list.any? do |entry|
        entry.project && CertifiedPayrollProjectRegime.where(company_id: @company.id, project_id: entry.project_id, effective_on: ..entry.work_date)
          .where("ends_on IS NULL OR ends_on >= ?", entry.work_date).exists?
      end
    end

    def members
      @members ||= begin
        chains = originals.map do |original|
          run = run_of(original)
          if delegates?(original)
            days = certified_days_of(original)
            hours = days.sum(ZERO) { |_, value| value }
            # A certified paycheck stays a covered G6 member whatever its live hours read.
            covered = covered_entries?(live_entries(run.id)) ||
              frozen_lines.any? { |line| line.payroll_item_id == original.id && line.project_regime_ids.any? }
            Member.new(run: run, hours: hours, certified_hours: hours, covered: covered, negative: false, days: days_hash(days),
              delegates: true, item: original)
          else
            ordinary_member(run, [ original ] + supplementals_of(original))
          end
        end
        chains + orphan_members + no_paycheck_members
      end
    end

    # Active supplementals whose original's run isn't financially included,
    # netted per original, dated by the original's pay period.
    def orphan_members
      PayrollItem.where(company_id: @company.id, employee_id: @employee_id, payroll_reversed_at: nil, pay_period_id: included_runs.select(:id))
        .where.not(correction_for_payroll_item_id: nil).to_a.group_by(&:correction_for_payroll_item_id).filter_map do |original_id, group|
        original = PayrollItem.find_by(id: original_id)
        next unless original
        next if original.payroll_reversed_at.nil? && included_runs.where(id: original.pay_period_id).exists?

        period = PayPeriod.find(original.pay_period_id)
        next unless period.start_date <= @week_end && period.end_date >= @week

        ordinary_member(period, group)
      end
    end

    def no_paycheck_members
      paid_runs = PayrollItem.where(company_id: @company.id, employee_id: @employee_id).where(pay_period_id: entries.map(&:pay_period_id))
        .pluck(:pay_period_id)
      entries.map(&:pay_period_id).uniq.reject { |run_id| paid_runs.include?(run_id) }.filter_map do |run_id|
        live = live_entries(run_id)
        next if live.empty?

        hours = live.sum(ZERO, &:hours_worked)
        Member.new(run: live.first.pay_period, hours: hours, certified_hours: hours, covered: covered_entries?(live), negative: false,
          days: days_hash(live.map { |entry| [ entry.work_date, entry.hours_worked.to_d ] }), delegates: true, item: nil)
      end
    end

    def negative_message
      member = members.find(&:negative)
      return unless member

      "#{name} has negative hours on the #{label(member.run)} payroll. Negative hours can't offset hours worked on another payroll."
    end

    # Each (regime, work date) on the week's covered certified hours.
    def regime_dates
      @regime_dates ||= begin
        keys_by_date = entries.select { |entry| entry.project && live_entries(entry.pay_period_id).include?(entry) }.flat_map do |entry|
        CertifiedPayrollProjectRegime.where(company_id: @company.id, project_id: entry.project_id, effective_on: ..entry.work_date)
          .where("ends_on IS NULL OR ends_on >= ?", entry.work_date).pluck(:regime_key).map { |key| [ key, entry.work_date ] }
      end
        keys_by_date += frozen_lines.flat_map { |line| Array(line.regime_floors).map { |floor| [ floor["regime_key"], line.work_date ] } }
        keys_by_date.uniq
      end
    end

    def thresholds
      @thresholds ||= OvertimeAllocation.thresholds(company_id: @company.id, week_start: @week, regime_dates: regime_dates)
    end

    def total_hours
      members.sum(ZERO) { |member| [ member.hours, ZERO ].max }
    end

    # The first day whose certified hours pass the daily threshold, as
    # [date, hours]; or [nil, hours] when ordinary hours that can't be placed by
    # date could put a day past it (fail closed).
    def daily_excess
      daily = thresholds.last
      return unless daily

      totals = members.each_with_object(Hash.new(ZERO)) { |member, sums| member.days.each { |date, hours| sums[date] += hours } }
      date, hours = totals.sort.find { |_, value| value > daily }
      return [ date, hours ] if date
      return [ nil, total_hours ] if total_hours > daily && members.any? { |member| member.hours.positive? && member.days.empty? }

      nil
    end

    # The one member paying the week, when it is paid from certified hours.
    def sole_certified_member
      paid = members.select { |member| member.hours.positive? }
      paid.first if paid.one? && paid.first.delegates
    end

    def overtime_message
      excess = daily_excess
      return if total_hours <= thresholds.first && excess.nil?

      member = sole_certified_member
      return additions_message(member) if member

      if total_hours <= thresholds.first
        date, hours = excess
        where = date ? "on #{CertifiedPayroll::LongDate.call(date)}" : "in the week of #{CertifiedPayroll::LongDate.call(@week)}"
        return "#{name} worked #{format('%.2f', hours)} hours #{where}, over the #{format('%.2f', thresholds.last)}-hour daily overtime " \
          "threshold. #{BLOCKED}"
      end

      "#{name} worked #{format('%.2f', total_hours)} hours in the week of #{CertifiedPayroll::LongDate.call(@week)}. #{BLOCKED}"
    end

    # §11.6, P1-2: a week holding certified hours whose dates, or the six
    # days before, fall under more than one workweek definition overlaps an
    # old and a new workweek. 29 CFR 778.301-778.302 then needs overtime under
    # both and the greater paid; that isn't calculated, so the week blocks.
    # Round 2: only a week with certified hours is checked (fix 1), and each
    # date is read by the definition that governed it, so a date before the
    # company's first workweek row is the Sunday default rather than the
    # run's pinned definition (fix 2). TimeEntries.workweek_for, which ordinary
    # payroll and the entry grid use, is unchanged.
    def boundary_message
      return unless certified_hours?

      definitions = ((@week - 6)..@week_end).to_h { |date| [ date, governing_definition(date) ] }
      return mismatch_message if definitions.values.uniq.one?

      change = definitions.keys.drop(1).find { |date| definitions[date] != definitions[date - 1] }
      "#{name} has certified hours in the week of #{CertifiedPayroll::LongDate.call(@week)}, which overlaps a change to the " \
        "company's workweek on #{CertifiedPayroll::LongDate.call(change)}. Overtime across a workweek change isn't calculated yet, " \
        "so this payroll can't be approved. Move the workweek change to a date outside weeks with certified hours, or take these " \
        "hours off certified payroll."
    end

    # The calculation groups hours by TimeEntries.workweek_for, which falls
    # back to the run's pinned definition on a date no row covers. A certified
    # date grouped by a definition that didn't govern it blocks too.
    def mismatch_message
      dated = entries.select { |entry| live_entries(entry.pay_period_id).include?(entry) }.map { |entry| [ entry.pay_period, entry.work_date ] } +
        frozen_lines.map { |line| [ run_of_id(line.pay_period_id), line.work_date ] }
      _, date = dated.sort_by { |_, work_date| work_date }.find do |run, work_date|
        TimeEntries.workweek_for(run, work_date).values_at(:start_weekday, :timezone) != governing_definition(work_date)
      end
      return unless date

      "#{name}'s certified hours on #{CertifiedPayroll::LongDate.call(date)} are grouped by a workweek that wasn't in effect " \
        "that day. Overtime across a workweek change isn't calculated yet, so this payroll can't be approved. Move the workweek " \
        "change to a date outside weeks with certified hours, or take these hours off certified payroll."
    end

    def run_of_id(run_id)
      overlapping_runs.find { |run| run.id == run_id } || PayPeriod.find(run_id)
    end

    def certified_hours?
      entries.any? { |entry| entry.hours_worked.to_d.positive? && live_entries(entry.pay_period_id).include?(entry) } ||
        frozen_lines.any? { |line| line.hours_worked.to_d.positive? }
    end

    # [start weekday, timezone] of the workweek row in effect on the date, or
    # TimeEntries' default when no row is.
    def governing_definition(date)
      week = CompanyWorkweek.for_date(@company.id, date)
      [ week&.starts_on_weekday || 0, week&.timezone.presence || TimeEntries::DEFAULT_TIMEZONE ]
    end

    # The workweeks holding a paycheck's certified hours: its entries on the
    # run and its saved lines.
    def paycheck_weeks(item)
      run = run_of(item)
      dates = CertifiedPayrollTimeEntry.where(company_id: @company.id, employee_id: @employee_id, pay_period_id: item.pay_period_id)
        .distinct.pluck(:work_date)
      (dates.map { |date| self.class.week_start(run, date) } +
        PayrollItemCertifiedLine.where(payroll_item_id: item.id).distinct.pluck(:workweek_started_on)).uniq
    end

    # §11.3, §11.6: the calculation's regular rate holds only the certified
    # paycheck's own bonus and taxable additions, attributed to the paycheck's
    # one workweek. With more than one workweek the earning week isn't known
    # (29 CFR 778.209(a)), so overtime plus an addition blocks (P1-3).
    def additions_message(member)
      if member.item && RegularRateAdditions.components(member.item).any? && paycheck_weeks(member.item).size > 1
        # A correction run must hold the voided run's whole pay period, so it
        # can't be split by week (round 2, fix 4).
        advice = if member.run.correction_status == "correction"
          "A correction run must hold the whole original pay period, so take the addition off it and contact Cornerstone " \
            "support to pay the addition."
        else
          "Pay each workweek on its own payroll and put the addition on the week it was earned in."
        end
        return "#{name}'s paycheck on the #{label(member.run)} payroll covers more than one workweek, has overtime, and has a bonus " \
          "or other addition. Certified overtime can't tell which week the addition was earned in yet, so this payroll can't be " \
          "approved. #{advice}"
      end
      if member.item && (labels = RegularRateAdditions.payroll_field_labels(member.item)).any?
        return "#{name}'s paycheck on the #{label(member.run)} payroll has overtime and a recurring payroll field " \
          "(#{labels.uniq.to_sentence}). Certified overtime can't include recurring payroll fields in the regular rate yet; " \
          "remove it from this payroll, or enter it as a bonus or custom earning."
      end

      others = items.reject { |item| item.id == member.item&.id }
      others += supplementals_of(member.item) if member.item
      other = others.uniq(&:id).sort_by(&:id).find do |item|
        RegularRateAdditions.components(item).any? || RegularRateAdditions.payroll_field_labels(item).any?
      end
      return unless other

      # Round 2, fix 5: say where the addition goes. A paycheck with more than
      # one workweek can't take it either (P1-3), so that case goes to support.
      advice = if member.item && paycheck_weeks(member.item).size > 1
        "Take the addition off the #{label(run_of(other))} payroll and contact Cornerstone support to pay it."
      else
        "Move the addition to the #{label(member.run)} payroll with the hours."
      end
      "#{name} has overtime in the week of #{CertifiedPayroll::LongDate.call(@week)} and a bonus or other addition on the " \
        "#{label(run_of(other), kind: true)} payroll. Certified overtime includes such pay in the regular rate only when it is on " \
        "the same payroll as the hours, so this payroll can't be approved. #{advice}"
    end

    def g6_message
      return unless members.any?(&:covered)

      paid = members.select { |member| member.hours.positive? }
      return if paid.size <= 1

      runs = paid.map(&:run).uniq(&:id).sort_by { |run| [ run.start_date, run.id ] }.map { |run| label(run, kind: true) }
      "#{name}'s week of #{CertifiedPayroll::LongDate.call(@week)} is on #{paid.size == 2 ? 'two' : paid.size} payrolls: #{runs.to_sentence}. " \
        "Certified pay can't be split yet; pay the whole week on one payroll. Covered work needs a weekly pay schedule aligned to the workweek."
    end

    def label(run, kind: false) = self.class.run_label(run, kind: kind)

    # "June 7–13", or with kind "June 7–13 (regular)", for messages.
    def self.run_label(run, kind: false)
      dates = if run.start_date == run.end_date
        run.start_date.strftime("%B %-d")
      elsif run.start_date.month == run.end_date.month
        "#{run.start_date.strftime('%B %-d')}–#{run.end_date.day}"
      else
        "#{run.start_date.strftime('%B %-d')}–#{run.end_date.strftime('%B %-d')}"
      end
      return dates unless kind

      type = if run.correction_status == "correction" then "correction"
      elsif run.cycle == "regular" && run.run_purpose == "regular" then "regular"
      else "off-cycle"
      end
      "#{dates} (#{type})"
    end

    def name
      @name ||= Employee.find(@employee_id).full_name
    end
  end
end
