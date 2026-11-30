# frozen_string_literal: true

class Federal941FilingLiabilities
  attr_reader :rounding_residual, :rounding_date

  def initialize(raw:, range:, line12:, reviewed_rounding: 0)
    @range = range
    @line12 = line12.to_d
    @unallocated_reduction = 0.to_d
    @rounding_residual = 0.to_d
    @daily = allocate(raw.select { |date, _| range.cover?(date) })
    last = @daily.last
    if last && @unallocated_reduction.zero? && last[:amount] + reviewed_rounding >= 0
      last[:amount] += reviewed_rounding
      @rounding_residual = reviewed_rounding
      @rounding_date = last[:pay_date] unless reviewed_rounding.zero?
    end
  end

  attr_reader :daily, :unallocated_reduction

  def monthly
    totals = daily.group_by { |row| row.fetch(:pay_date)[0, 7] }
    (0..2).map do |offset|
      month = @range.begin >> offset
      { month: month.strftime("%B %Y"), total_liability: total(totals.fetch(month.strftime("%Y-%m"), [])) }
    end
  end

  def ties_out?
    unallocated_reduction.zero? && total(daily) == @line12
  end

  private

  def allocate(raw)
    carry = 0.to_d
    rows = raw.sort.map do |date, amount|
      net = amount.to_d.round(2) - carry
      carry = [ -net, 0.to_d ].max
      { pay_date: date.iso8601, amount: [ net, 0.to_d ].max }
    end
    rows.reverse_each do |row|
      break unless carry.positive?

      reduction = [ row[:amount], carry ].min
      row[:amount] -= reduction
      carry -= reduction
    end
    @unallocated_reduction = carry
    rows
  end

  def total(rows)
    rows.sum(0.to_d) { |row| row.fetch(:amount) }
  end
end
