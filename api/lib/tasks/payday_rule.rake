# frozen_string_literal: true

require_relative "../rls_task"

require "csv"

namespace :payday_rule do
  desc "Read-only: existing future regular pay periods whose payday falls on a weekend or bank holiday " \
    "(FROM=YYYY-MM-DD, default today; optional COMPANY_ID). Nothing is changed."
  RlsTask.system affected_periods: :environment do
    from = ENV["FROM"].present? ? Date.iso8601(ENV.fetch("FROM")) : PayrollBusinessClock.today
    # Database-enforced read-only transaction: no pay date is moved or stamped.
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
      companies = ENV["COMPANY_ID"] ? Company.where(id: Integer(ENV.fetch("COMPANY_ID"))) : Company.all

      puts "# Existing regular pay periods paid on or after #{from.iso8601} whose stored pay date is a bank closure"
      puts "# or differs from what a rule would propose. Stored dates are never moved by the rule."
      puts CSV.generate_line(%w[
        company_id company pay_period_id status start_date end_date stored_pay_date closure scheduled_pay_date
        company_rule company_rule_pay_on company_rule_status default_rule_pay_on default_rule_status default_rule_reason
      ])
      companies.order(:id).find_each do |company|
        # A savepoint per company, so one company's SQL error can't abort the rest.
        ActiveRecord::Base.transaction(requires_new: true) do
          rule, calendar = PaydayRule.settings_for(company, on: from)
          PayPeriod.where(company_id: company.id, cycle: "regular", run_purpose: "regular", correction_status: nil,
            parallel_run: false, test_workspace_role: nil).where(pay_date: from..).includes(:company_pay_schedule).order(:pay_date, :id)
            .each do |period|
            schedule = period.company_pay_schedule
            closure = begin
              BankingCalendar.closure_reason(period.pay_date, calendar: calendar)
            rescue BusinessCalendar::UnsupportedYearError
              "calendar unavailable"
            end
            current = PaydayRule.decide_for(schedule, period.end_date, rule: rule, calendar: calendar)
            default = PaydayRule.decide_for(schedule, period.end_date, rule: PaydayRule::DEFAULT_RULE, calendar: calendar)
            next if closure.nil? && [ current, default ].all? { |decision| decision.nil? || decision.pay_on == period.pay_date }

            puts CSV.generate_line([
              company.id, company.name, period.id, period.status, period.start_date, period.end_date, period.pay_date, closure,
              current&.scheduled_on, rule, current&.pay_on, current&.status, default&.pay_on, default&.status, default&.reason
            ])
          end
        end
      rescue StandardError => e
        # One company's problem must not hide every other company's result.
        warn "company #{company.id}: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      end

      puts
      puts "# Pay counts per calendar year on each current automatic schedule, under the company's rule and the default rule"
      puts CSV.generate_line(%w[company_id company schedule_id frequency pay_date_rule year company_rule company_rule_count default_rule_count expected flags])
      companies.order(:id).find_each do |company|
        schedule = CompanyPaySchedule.for_date(company.id, from)
        next unless schedule && schedule.scheduled_pay_date_for(from).present?

        ActiveRecord::Base.transaction(requires_new: true) do
          rule, calendar = PaydayRule.settings_for(company, on: from)
          [ from.year, from.year + 1 ].each do |year|
            current = PaydayRule.year_calendar(schedule, year, rule: rule, calendar: calendar)
            default = PaydayRule.year_calendar(schedule, year, rule: PaydayRule::DEFAULT_RULE, calendar: calendar)
            flags = (current[:flags] + default[:flags]).map { |flag| flag[:message] }.uniq.join(" ")
            puts CSV.generate_line([ company.id, company.name, schedule.id, schedule.frequency, schedule.pay_date_rule, year, rule,
              current[:count], default[:count], current[:expected_count], flags ])
          end
        end
      rescue StandardError => e
        warn "company #{company.id}: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      end
    end
  end
end
