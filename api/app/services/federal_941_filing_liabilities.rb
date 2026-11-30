# frozen_string_literal: true

class Federal941FilingLiabilities
  def initialize(raw:, range:, line12:)
    @raw = raw.select { |date, _| range.cover?(date) }
    @range = range
    @line12 = line12.to_d
  end

  def daily
    @daily ||= begin
      carry = 0.to_d
      @raw.sort.map do |date, amount|
        net = amount.to_d.round(2) + carry
        carry = [ net, 0.to_d ].min
        { pay_date: date.iso8601, amount: [ net, 0.to_d ].max }
      end
    end
  end

  def monthly
    totals = daily.group_by { |row| row.fetch(:pay_date)[0, 7] }
    (0..2).map do |offset|
      month = @range.begin >> offset
      { month: month.strftime("%B %Y"), total_liability: total(totals.fetch(month.strftime("%Y-%m"), [])) }
    end
  end

  def ties_out?
    total(daily) == @line12
  end

  private

  def total(rows)
    rows.sum(0.to_d) { |row| row.fetch(:amount) }
  end
end
