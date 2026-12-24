# frozen_string_literal: true

# A company's legal workweeks, loaded once and resolved in memory, for code
# that needs the workweek start for many dates. The same weekday arithmetic
# as the hours worksheet and salary time allocation (Sunday when no workweek
# is on file).
class CompanyWorkweekCalendar
  def initialize(company_id)
    @workweeks = CompanyWorkweek.where(company_id: company_id).order(effective_on: :desc, id: :desc).to_a
  end

  def start_of(date)
    start_weekday = workweek_on(date)&.starts_on_weekday || 0
    date - ((date.wday - start_weekday) % 7).days
  end

  private

  def workweek_on(date)
    @workweeks.find { |workweek| workweek.effective_on <= date && (workweek.ends_on.nil? || workweek.ends_on >= date) }
  end
end
