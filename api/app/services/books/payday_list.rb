# frozen_string_literal: true

module Books
  # The list can load before the entry checks for individual paydays finish.
  # Read only a bounded page and its saved paycheck totals here.
  module PaydayList
    PAGE_SIZE = 10

    module_function

    def call(company:, page:)
      page = page.to_s.to_i.clamp(1, 10_000)
      periods = PayPeriod.committed.where(company: company).where.not(committed_at: nil)
        .order(pay_date: :desc, id: :desc).offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1)
        .pluck(:id, :pay_date, :start_date, :end_date)
      rows = periods.first(PAGE_SIZE)
      totals = PayrollItem.where(company: company, pay_period_id: rows.map(&:first)).group(:pay_period_id).sum(:net_pay)
      {
        paydays: rows.map do |id, pay_date, start_date, end_date|
          { id: id, pay_date: pay_date, start_date: start_date, end_date: end_date,
            take_home_cents: ((totals[id] * 100).to_i if totals.key?(id)) }
        end,
        page: page, has_next_page: periods.length > PAGE_SIZE
      }
    end
  end
end
