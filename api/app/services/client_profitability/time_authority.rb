# frozen_string_literal: true

module ClientProfitability
  # Which source counts for each person and date in practice profitability
  # (p2.07): Tax's Work Hours feed ("legacy") or Payroll's own time
  # ("native"). One authority per person and date, so the same work is never
  # counted twice across the time change.
  #
  # - A person with their own switch date (a Tax user, or a time-only
  #   contributor) is native from that date.
  # - Everyone else is native from the company-wide switch date, if one is set.
  # - An employee with several Tax identities is native once all of them are:
  #   date_for_tax_user answers with that person-level date, so Tax rows and
  #   Payroll time always hand over on the same day.
  # - With no date, Tax stays the authority.
  #
  # Nothing here applies until the practice company uses Payroll's clock:
  # active? is false while the Phone clock switch is off and no switch date,
  # native time or imported staff time entry exists, and then the report and every
  # refresh behave exactly as before. native_time? is the same without the
  # imported staff time: a Tax refresh changes how it saves only for that,
  # since history imported before the cutover says nothing about Tax's feed.
  class TimeAuthority
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY

    attr_reader :company, :boundaries

    # nil when the organization has no live practice company.
    def self.for_organization(organization, settings: ClientProfitabilitySetting.find_by(organization_id: organization.id))
      company = settings&.effective_practice_company
      company && new(company)
    end

    def initialize(company)
      @company = company
      @boundaries = TimekeepingTimeAuthorityBoundary.active.where(company_id: company.id).includes(:set_by_user).order(:id).to_a
      @company_date = @boundaries.find { |boundary| boundary.subject_kind == "company" }&.effective_on
      @tax_user_dates = @boundaries.select { |boundary| boundary.subject_kind == "tax_user" }.to_h { |b| [ b.tax_user_id, b.effective_on ] }
      @time_only_dates = @boundaries.select { |boundary| boundary.subject_kind == "time_only_user" }.to_h { |b| [ b.user_id, b.effective_on ] }
      @tax_users_by_employee = linked_tax_users(company)
      @employee_by_tax_user = @tax_users_by_employee.flat_map { |employee_id, ids| ids.map { |id| [ id, employee_id ] } }.to_h
    end

    # Payroll's own time is in use: the Phone clock is on, or a switch date,
    # work line, clock session or time-only entry exists.
    def native_time?
      return @native_time unless @native_time.nil?

      @native_time = boundaries.any? || ModuleSwitch.on?(company, SWITCH_KEY) ||
        TimekeepingWorkLog.exists?(company_id: company.id) || TimekeepingTimeOnlyEntry.exists?(company_id: company.id) ||
        TimekeepingShift.exists?(company_id: company.id)
    end

    def active?
      return @active unless @active.nil?

      @active = native_time? || TimekeepingHistoryEntryRevision.exists?(company_id: company.id)
    end

    attr_reader :company_date

    # The date a Tax user's hours stop counting: their own, else the
    # company-wide one; for an employee with several Tax identities, the date
    # all of them have reached (see date_for_employee).
    def date_for_tax_user(tax_user_id)
      employee_id = @employee_by_tax_user[tax_user_id]
      return own_date_for_tax_user(tax_user_id) unless employee_id

      date_for_employee(@tax_users_by_employee.fetch(employee_id))
    end

    def date_for_time_only_user(user_id)
      @time_only_dates.fetch(user_id, @company_date)
    end

    # All of an employee's Tax identities must have switched; without one,
    # the company-wide date applies.
    def date_for_employee(tax_user_ids)
      return @company_date if tax_user_ids.empty?

      dates = tax_user_ids.map { |tax_user_id| own_date_for_tax_user(tax_user_id) }
      dates.include?(nil) ? nil : dates.max
    end

    def native_on?(switch_date, work_date)
      !switch_date.nil? && work_date >= switch_date
    end

    # The last date anyone can still be on Tax's feed, or nil while there is
    # no company-wide date (anyone without a date of their own stays on Tax).
    def legacy_through
      return nil unless @company_date

      ([ @company_date ] + @tax_user_dates.values).max - 1
    end

    # How a month counts:
    # - native: everyone was on Payroll's time for the whole month;
    # - confirmed_legacy: nobody had switched and Tax's feed covers the month;
    # - missing: nobody had switched and the feed doesn't cover it yet;
    # - transition: some of the month, or some people, on each side.
    def classify_month(month, covered:)
      first = month
      last = month.end_of_month
      dates = @tax_user_dates.values + @time_only_dates.values
      if @company_date && @company_date <= first && dates.all? { |date| date <= first }
        "native"
      elsif ([ @company_date ].compact + dates).none? { |date| date <= last }
        covered ? "confirmed_legacy" : "missing"
      else
        "transition"
      end
    end

    def as_json_summary(names: {})
      {
        company_switch_date: @company_date&.iso8601,
        legacy_through: legacy_through&.iso8601,
        boundaries: boundaries.map do |boundary|
          boundary.as_json_for_report.merge(name: names[subject_key(boundary)])
        end
      }
    end

    def subject_key(boundary)
      case boundary.subject_kind
      when "tax_user" then boundary.tax_user_id
      when "time_only_user" then "time_only:#{boundary.user_id}"
      end
    end

    private

    def own_date_for_tax_user(tax_user_id)
      @tax_user_dates.fetch(tax_user_id, @company_date)
    end

    # { employee_id => [tax_user_id, ...] } from active links to this
    # company's employees.
    def linked_tax_users(company)
      WorkHourStaffLink.active.where(organization_id: company.organization_id, disposition: "employee")
                       .joins(:employee).where(employees: { company_id: company.id })
                       .pluck(:employee_id, :tax_user_id).group_by(&:first).transform_values { |pairs| pairs.map(&:last).sort }
    end
  end
end
