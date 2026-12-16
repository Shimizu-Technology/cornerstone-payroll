# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §6 and §10 I1: round each
# workweek's exact total once, half up, then floored cents plus the largest
# remainders, ties by the full ordering key.
RSpec.describe CertifiedPayroll::CentAllocation do
  def dollars(values) = values.map { |value| BigDecimal(value) }

  it "allocates the §7.9 basic and cash amounts to the cent" do
    basic = described_class.allocate([ [ 0, BigDecimal("38.33325") ], [ 1, BigDecimal("49.833225") ], [ 2, BigDecimal("26.833275") ] ])
    cash = described_class.allocate([ [ 0, BigDecimal("2.77775") ], [ 1, BigDecimal("3.611075") ], [ 2, BigDecimal("1.944425") ] ])
    expect(basic).to eq(dollars(%w[38.33 49.83 26.84]))
    expect(basic.sum).to eq(BigDecimal("115.00"))
    expect(cash).to eq(dollars(%w[2.78 3.61 1.94]))
    expect(cash.sum).to eq(BigDecimal("8.33"))
  end

  it "breaks equal remainders by the ordering key, never by input order" do
    # Three lines of 1.005: exact 3.015 rounds to 3.02, floors 3.00, k = 2.
    lines = [ [ [ Date.new(2026, 6, 10), 1, 1 ], BigDecimal("1.005") ], [ [ Date.new(2026, 6, 8), 1, 1 ], BigDecimal("1.005") ],
      [ [ Date.new(2026, 6, 9), 1, 1 ], BigDecimal("1.005") ] ]
    expect(described_class.allocate(lines)).to eq(dollars(%w[1.00 1.01 1.01]))
    expect(described_class.allocate(lines.reverse)).to eq(dollars(%w[1.01 1.01 1.00]))
  end

  it "never gives a cent to a line with no remainder" do
    expect(described_class.allocate([ [ 0, BigDecimal("120") ], [ 1, BigDecimal("0.004") ], [ 2, BigDecimal("0.004") ] ]))
      .to eq(dollars(%w[120.00 0.01 0.00]))
  end

  it "holds the invariants over generated weeks (seeded)" do
    random = Random.new(20_261_214)
    500.times do
      count = random.rand(1..9)
      lines = Array.new(count) do |index|
        hours = BigDecimal(random.rand(1..96_000).to_s) / 10_000
        rate = BigDecimal(random.rand(0..600_000).to_s) / 10_000
        [ [ Date.new(2026, 6, 7) + random.rand(0..6), index ], hours * rate ]
      end
      exact = lines.sum(BigDecimal("0")) { |_, amount| amount }
      allocated = described_class.allocate(lines)
      remainders = lines.map { |_, amount| (amount * 100) - (amount * 100).floor }
      floors = lines.sum { |_, amount| (amount * 100).floor }
      k = (exact * 100).round(0, BigDecimal::ROUND_HALF_UP).to_i - floors

      expect(allocated.sum).to eq(exact.round(2, BigDecimal::ROUND_HALF_UP))
      expect(k).to be_between(0, remainders.count(&:positive?))
      expect(allocated.zip(lines).all? { |amount, (_, value)| amount >= 0 && (amount - value).abs < BigDecimal("0.01") }).to be(true)
      expect(described_class.allocate(lines)).to eq(allocated)
    end
  end
end
