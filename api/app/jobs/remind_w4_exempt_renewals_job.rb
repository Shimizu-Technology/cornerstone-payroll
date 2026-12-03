# frozen_string_literal: true

class RemindW4ExemptRenewalsJob < ApplicationJob
  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  def perform(as_of = PayrollBusinessClock.today.iso8601)
    date = Date.iso8601(as_of)
    edition = W4FormEdition.for(date.year - 1)
    return unless edition

    # Each phase stays due until the next one starts, so a missed daily run
    # catches up later; the per-year, per-phase dedupe keys stop repeats.
    week_before = edition.exempt_renewal_deadline - 7
    phase = if date >= week_before && date <= edition.exempt_renewal_deadline
      "week_before"
    elsif date >= january_business_day(date.year) && date < week_before
      "january"
    end
    return unless phase

    company_ids = TenantScope.as_system(reason: "Discover companies with Digital W-4 renewal reminders") do
      CompanyModuleSwitch.open.where(key: W4LockInGuard::KEY).distinct.pluck(:company_id)
    end
    company_ids.each do |company_id|
      TenantScope.with_company(company_id) do
        company = Company.find(company_id)
        next if company.demo? || company.practice_copy?

        Company.transaction do
          company.lock!
          ModuleSwitch.with_open_or_skip(company, W4LockInGuard::KEY) do
            candidate_ids = EmployeeW4Election.where(company_id: company_id, withholding_exempt: true, exempt_tax_year: edition.year)
              .select(:employee_id)
            company.employees.active.where(id: candidate_ids).find_each do |employee|
              if W4ExemptLapseService.renewal_needed?(employee, edition, as_of: date)
                # A January run missed entirely still owes the client and staff notices.
                PortalNotifications.w4_renewal!(employee, edition: edition, phase: "january", employee_reminder: false) if phase == "week_before"
                PortalNotifications.w4_renewal!(employee, edition: edition, phase: phase)
              end
            end
          end
        end
      end
    end
  end

  private

  def january_business_day(year)
    date = Date.new(year, 1, 1)
    until !date.saturday? && !date.sunday? && (BusinessCalendar.supported_years.exclude?(year) ||
        BusinessCalendar.business_day?(date, jurisdiction: :guam))
      date = date.next_day
    end
    date
  end
end
