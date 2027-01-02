# frozen_string_literal: true

module Books
  # The list can load before the entry checks for individual paydays finish.
  # Read only a bounded page and its saved paycheck totals here.
  module PaydayList
    PAGE_SIZE = 10

    module_function

    def call(company:, page:)
      page = page.to_s.to_i.clamp(1, 10_000)
      periods = rows(PayPeriod.committed.where(company: company).where.not(committed_at: nil)
        .order(pay_date: :desc, id: :desc).offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1))
      shown = periods.first(PAGE_SIZE)
      totals = PayrollItem.where(company: company, pay_period_id: shown.pluck(:id)).group(:pay_period_id).sum(:net_pay)
      {
        paydays: shown.map { |row| row.merge(take_home_cents: ((totals[row[:id]] * 100).to_i if totals.key?(row[:id]))) },
        page: page, has_next_page: periods.length > PAGE_SIZE
      }
    end

    def rows(periods)
      periods.pluck(:id, :pay_date, :start_date, :end_date, :run_purpose, :correction_status).map do |id, pay_date, start_date, end_date, purpose, correction|
        { id: id, pay_date: pay_date, start_date: start_date, end_date: end_date, run_type: run_type(purpose, correction) }
      end
    end

    # Only what the run itself records. A regular payday has no type.
    def run_type(purpose, correction)
      return "correction" if purpose == "correction" || correction == "correction"

      "bonus" if purpose == "bonus"
    end
  end
end
