# frozen_string_literal: true

module Timekeeping
  # The statutory timing a final-pay rehearsal is measured against (p3.11).
  #
  # Guam wage payment on separation (22 GCA § 3201, summarized in
  # docs/GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md):
  #   - discharge: wages are due immediately; the Department of Labor's FAQ
  #     allows "immediately, or by the next business day", so the rehearsal
  #     measures delivery against the end of the next Guam business day;
  #   - resignation: wages are due by the next regular payday;
  #   - disputed wages (§ 3202): pay the conceded amount unconditionally and on
  #     time, tell the worker and the Director of Labor, and keep the rest open.
  # The resignation notice the worker gave is recorded as evidence only. The
  # rules are versioned so a counsel-approved change is a new ruleset, never a
  # rewrite of what an earlier rehearsal was measured against.
  module FinalPayRules
    RULESET_VERSION = "guam-22gca-3201-2026-12"
    DISPUTE_CITATION = "22 GCA § 3202"
    RULES = {
      "discharge" => { key: "discharge_next_business_day", citation: "22 GCA § 3201(a)",
                       summary: "Due immediately; delivered by the end of the next Guam business day at the latest." },
      "resignation" => { key: "resignation_next_regular_payday", citation: "22 GCA § 3201(b)",
                         summary: "Due by the next regular payday." }
    }.freeze

    Deadline = Data.define(:rule_key, :citation, :summary, :deadline_on, :deadline_at, :basis, :ruleset_version) do
      def as_json(*)
        { "rule_key" => rule_key, "citation" => citation, "summary" => summary, "deadline_on" => deadline_on.iso8601,
          "deadline_at" => deadline_at.utc.iso8601, "basis" => basis, "ruleset_version" => ruleset_version }
      end
    end

    class UnknownKind < StandardError; end

    module_function

    def deadline(kind:, separated_on:, regular_payday: nil, final_run_pay_date: nil)
      rule = RULES.fetch(kind.to_s) { raise UnknownKind, "Separation kind must be discharge or resignation" }
      day, basis = if kind.to_s == "discharge"
        next_business_day(separated_on)
      elsif regular_payday
        [ regular_payday, "next_regular_payday" ]
      else
        [ final_run_pay_date, "final_run_pay_date" ]
      end
      raise UnknownKind, "No payday is known for this separation" unless day

      Deadline.new(rule_key: rule[:key], citation: rule[:citation], summary: rule[:summary], deadline_on: day,
        deadline_at: end_of_day(day), basis: basis, ruleset_version: RULESET_VERSION)
    end

    def next_business_day(date)
      [ BusinessCalendar.add_business_days(date, 1, jurisdiction: :guam), "next_guam_business_day" ]
    rescue BusinessCalendar::UnsupportedYearError
      cursor = date + 1
      cursor += 1 while cursor.saturday? || cursor.sunday?
      [ cursor, "next_weekday_calendar_unavailable" ]
    end

    # timestamp(6) columns hold microseconds. Truncate to them so a deadline and
    # the evidence measured against it compare the same way in Ruby and in the
    # database check constraints.
    def end_of_day(date)
      PayrollBusinessClock.zone.local(date.year, date.month, date.day).end_of_day.utc.floor(6)
    end

    def start_of_day(date)
      PayrollBusinessClock.zone.local(date.year, date.month, date.day).beginning_of_day.utc
    end

    # The next regular payday for a separation date, from the company's own
    # regular pay periods: the earliest pay date of a period that covers or
    # follows the separation date. When no such period exists yet, the first
    # payday strictly after the separation date. A prior period whose payday
    # falls on the separation date (end_date before it) is not the next payday.
    # When the worker's pay schedule is known its periods count first; a schedule
    # with no period on or after the separation date (it transitioned away via
    # ends_on) falls back to the company's regular periods.
    def regular_payday(company_id, separated_on, company_pay_schedule_id: nil)
      periods = PayPeriod.where(company_id: company_id, cycle: "regular", run_purpose: "regular", parallel_run: false,
        correction_status: nil, test_workspace_role: nil).where.not(status: "retired_history")
      scoped = company_pay_schedule_id ? periods.where(company_pay_schedule_id: company_pay_schedule_id) : nil
      (scoped && next_payday_in(scoped, separated_on)) || next_payday_in(periods, separated_on)
    end

    def next_payday_in(periods, separated_on)
      periods.where("end_date >= ? AND pay_date >= ?", separated_on, separated_on).minimum(:pay_date) ||
        periods.where("pay_date > ?", separated_on).minimum(:pay_date)
    end
  end
end
