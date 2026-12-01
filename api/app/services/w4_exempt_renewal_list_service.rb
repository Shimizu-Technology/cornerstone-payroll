# frozen_string_literal: true

# Staff renewal list of W-2 employees with Form W-4 exempt elections expiring
# at each edition's deadline (digital W-4 plan, sections 3.3 and 11).
class W4ExemptRenewalListService
  STATUS_ORDER = {
    "overdue" => 0,
    "renewal_required" => 1,
    "lapsed" => 2,
    "renewed" => 3
  }.freeze

  def initialize(company:, tax_year: nil, as_of: PayrollBusinessClock.today)
    @company = company
    @tax_year = tax_year.present? ? Integer(tax_year.to_s, 10) : nil
    @as_of = as_of.to_date
  end

  def call
    exempt_years = @tax_year ? [ @tax_year ] : W4FormEdition.years
    exempt_elections = EmployeeW4Election
      .where(company_id: company.id, withholding_exempt: true, exempt_tax_year: exempt_years)
      .includes(employee: [ :department, :employee_w4_elections ])
      .recent_first
      .to_a

    # Keep the latest exempt election per (employee_id, exempt_tax_year).
    latest_by_pair = {}
    exempt_elections.each do |election|
      next if election.employee.contractor?

      key = [ election.employee_id, election.exempt_tax_year ]
      latest_by_pair[key] ||= election
    end

    rows = latest_by_pair.values.filter_map { |election| build_row(election) }
    rows.sort_by! { |row| [ STATUS_ORDER.fetch(row[:renewal_status], 99), row[:renewal_due_on], row[:employee_name].downcase, row[:employee_id] ] }

    counts = {
      total: rows.size,
      overdue: rows.count { |row| row[:renewal_status] == "overdue" },
      renewal_required: rows.count { |row| row[:renewal_status] == "renewal_required" },
      lapsed: rows.count { |row| row[:renewal_status] == "lapsed" },
      renewed: rows.count { |row| row[:renewal_status] == "renewed" }
    }

    editions = W4FormEdition::EDITIONS.values.sort_by(&:year).map do |edition|
      {
        year: edition.year,
        exempt_renewal_deadline: edition.exempt_renewal_deadline.iso8601,
        lapse_effective_on: (edition.exempt_renewal_deadline + 1).iso8601
      }
    end

    {
      as_of: as_of.iso8601,
      tax_year: tax_year,
      company: {
        id: company.id,
        name: company.name
      },
      editions: editions,
      counts: counts,
      employees: rows
    }
  end

  private

  attr_reader :company, :tax_year, :as_of

  def build_row(exempt_election)
    employee = exempt_election.employee
    exempt_year = exempt_election.exempt_tax_year
    deadline = W4FormEdition.for(exempt_year)&.exempt_renewal_deadline || Date.new(exempt_year + 1, 2, 15)
    lapse_effective_on = deadline + 1

    # If replaced by a non-exempt election before the end of the exempt year,
    # the employee no longer has an exemption expiring at the deadline.
    governing_on_year_end = employee.w4_election_on(Date.new(exempt_year, 12, 31))
    if governing_on_year_end &&
        governing_on_year_end.id != exempt_election.id &&
        !governing_on_year_end.withholding_exempt? &&
        governing_on_year_end.source != "default_withholding"
      return nil
    end

    governing_after_deadline = employee.w4_election_on(lapse_effective_on)
    renewal_status = if governing_after_deadline&.withholding_exempt? && governing_after_deadline.exempt_tax_year == exempt_year
      as_of > deadline ? "overdue" : "renewal_required"
    elsif governing_after_deadline&.source == "system_exempt_lapse"
      "lapsed"
    else
      "renewed"
    end

    upcoming_after_deadline = employee.employee_w4_elections
      .select { |election| election.effective_on > lapse_effective_on && election.source != "system_exempt_lapse" }
      .min_by { |election| [ election.effective_on, election.id ] }

    {
      employee_id: employee.id,
      employee_name: employee.full_name,
      employee_status: employee.status,
      department_name: employee.department&.name,
      exempt_election_id: exempt_election.id,
      exempt_tax_year: exempt_year,
      w4_form_version: exempt_election.w4_form_version,
      effective_on: exempt_election.effective_on.iso8601,
      w4_signed_on: exempt_election.w4_signed_on&.iso8601,
      received_on: exempt_election.received_on&.iso8601,
      w4_source_reference: EmployeeW4SummaryBuilder.mask_tax_ids_in_text(exempt_election.w4_source_reference),
      renewal_due_on: deadline.iso8601,
      lapse_effective_on: lapse_effective_on.iso8601,
      days_until_deadline: (deadline - as_of).to_i,
      renewal_status: renewal_status,
      replacement_election_id: renewal_status == "renewed" ? governing_after_deadline&.id : nil,
      replacement_effective_on: renewal_status == "renewed" ? governing_after_deadline&.effective_on&.iso8601 : nil,
      upcoming_replacement_effective_on: upcoming_after_deadline&.effective_on&.iso8601
    }
  end
end
