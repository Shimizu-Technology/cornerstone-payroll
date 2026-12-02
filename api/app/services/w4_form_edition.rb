# frozen_string_literal: true

# Final IRS Form W-4 editions payroll accepts, one entry per form year. Adding
# a year is a reviewed change made with the annual tax update; draft IRS forms
# are never listed. The official template, its field map and the verbatim
# form text join each entry with the PDF renderer (digital W-4 slice W4-3).
class W4FormEdition
  Edition = Data.define(:year, :available_on, :exempt_renewal_deadline, :step3_child_amount, :page_count, :source_url) do
    # An exempt claim on this edition covers wages paid through the deadline.
    def exemption_expired_on?(date)
      date.to_date > exempt_renewal_deadline
    end
  end

  EDITIONS = {
    # Form W-4 (2026): "claim exemption … for 2026 … by February 16, 2027"
    # (Feb 15, 2027 is Washington's Birthday). DRT confirms the Guam date.
    2026 => Edition.new(
      year: 2026,
      # Offered for the 2026 Guam year; earlier years aren't signed in the app.
      available_on: Date.new(2026, 1, 1),
      exempt_renewal_deadline: Date.new(2027, 2, 16),
      step3_child_amount: BigDecimal("2200"),
      page_count: 5,
      source_url: "https://www.irs.gov/pub/irs-pdf/fw4.pdf"
    )
    # TODO: Register the 2027 Form W-4 edition only after the IRS publishes the
    # final 2027 Form W-4 (never draft forms) with its verified renewal deadline,
    # Step 3 child amount, page count, and source URL citation.
  }.freeze

  def self.for(year)
    EDITIONS[year.to_i]
  end

  def self.fetch(year)
    self.for(year) || raise(KeyError, "No final Form W-4 edition is recorded for #{year}")
  end

  def self.years
    EDITIONS.keys.sort
  end

  # The editions an employee may sign on a date: the current Guam year's
  # form, and next year's once its final edition is recorded and available.
  def self.offered_on(date = PayrollBusinessClock.today)
    date = date.to_date
    EDITIONS.values.select { |edition| edition.year.in?([ date.year, date.year + 1 ]) && edition.available_on <= date }
      .sort_by(&:year)
  end
end
