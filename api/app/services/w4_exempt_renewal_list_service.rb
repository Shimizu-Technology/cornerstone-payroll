# frozen_string_literal: true

# Renewal list of W-2 employees with Form W-4 exempt elections expiring at each
# edition's deadline (digital W-4 plan, sections 3.3, 4.6, 8, and 11).
#
# Staff audience returns operational renewal fields without free-text filing
# locations. Client audience returns only minimal outreach fields (employee name,
# deadline, and renewal status) with no tax details.
class W4ExemptRenewalListService
  STATUS_ORDER = {
    "overdue" => 0,
    "renewal_required" => 1,
    "lapsed" => 2,
    "renewed" => 3
  }.freeze

  def initialize(company:, tax_year: nil, as_of: PayrollBusinessClock.today, audience: :staff)
    @company = company
    @tax_year = tax_year.present? ? Integer(tax_year.to_s, 10) : nil
    @as_of = as_of.to_date
    @audience = audience.to_sym
  end

  def call
    exempt_years = @tax_year ? [ @tax_year ] : W4FormEdition.years
    exempt_elections = EmployeeW4Election
      .where(company_id: company.id, withholding_exempt: true, exempt_tax_year: exempt_years)
      .includes(employee: [ :department, :employee_w4_elections, :employee_withholding_letters ])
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

    if client_audience?
      return {
        as_of: as_of.iso8601,
        company: {
          id: company.id,
          name: company.name
        },
        counts: counts,
        employees: rows
      }
    end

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

  attr_reader :company, :tax_year, :as_of, :audience

  def client_audience?
    audience == :client
  end

  def build_row(exempt_election)
    employee = exempt_election.employee
    exempt_year = exempt_election.exempt_tax_year
    deadline = W4FormEdition.for(exempt_year)&.exempt_renewal_deadline || Date.new(exempt_year + 1, 2, 15)
    lapse_effective_on = deadline + 1
    year_end = Date.new(exempt_year, 12, 31)

    # Decide outreach from the election governing at the renewal deadline, so a
    # December-received exemption taking effect in early January is included,
    # while an exemption replaced mid-year by a non-exempt W-4 is excluded.
    # Evaluate post-deadline replacements through as_of so an employee stays
    # lapsed until a later replacement takes effect, matching EmployeeW4SummaryBuilder.
    eval_date = [ lapse_effective_on, as_of ].max
    governing_on_deadline = employee.w4_election_on(deadline)
    governing_at_eval = employee.w4_election_on(eval_date)

    if governing_on_deadline&.withholding_exempt? && governing_on_deadline.exempt_tax_year == exempt_year
      if governing_at_eval&.withholding_exempt? && governing_at_eval.exempt_tax_year == exempt_year
        renewal_status = as_of > deadline ? "overdue" : "renewal_required"
        replacement = nil
      elsif governing_at_eval&.source == "system_exempt_lapse"
        renewal_status = as_of >= governing_at_eval.effective_on ? "lapsed" : "renewal_required"
        replacement = nil
      elsif governing_at_eval.nil? || governing_at_eval.source == "default_withholding"
        renewal_status = as_of > deadline ? "lapsed" : "renewal_required"
        replacement = nil
      else
        renewal_status = "renewed"
        replacement = governing_at_eval
      end
    elsif renewed_before_deadline?(governing_on_deadline, exempt_election: exempt_election, exempt_year: exempt_year, year_end: year_end)
      renewal_status = "renewed"
      replacement = governing_on_deadline
    else
      return nil
    end

    if client_audience?
      return {
        employee_id: employee.id,
        employee_name: employee.full_name,
        renewal_due_on: deadline.iso8601,
        renewal_status: renewal_status
      }
    end

    upcoming_after_deadline = employee.employee_w4_elections
      .select { |election| election.effective_on > eval_date && !election.source.in?(%w[default_withholding system_exempt_lapse]) }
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
      renewal_due_on: deadline.iso8601,
      lapse_effective_on: lapse_effective_on.iso8601,
      days_until_deadline: (deadline - as_of).to_i,
      renewal_status: renewal_status,
      replacement_election_id: replacement&.id,
      replacement_effective_on: replacement&.effective_on&.iso8601,
      upcoming_replacement_effective_on: upcoming_after_deadline&.effective_on&.iso8601
    }
  end

  def renewed_before_deadline?(candidate, exempt_election:, exempt_year:, year_end:)
    return false unless candidate
    return false if candidate.id == exempt_election.id
    return false if candidate.source.in?(%w[default_withholding system_exempt_lapse])

    (candidate.withholding_exempt? && candidate.exempt_tax_year.to_i > exempt_year) ||
      candidate.w4_form_version.to_i > exempt_year ||
      candidate.effective_on > year_end
  end
end
