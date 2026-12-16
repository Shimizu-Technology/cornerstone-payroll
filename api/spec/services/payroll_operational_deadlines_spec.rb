# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollOperationalDeadlines do
  def deadlines(end_date:, pay_date:, files: nil, approval: nil, **overrides)
    schedule = CompanyPaySchedule.new(client_files_due_days_before_payday: files, client_approval_due_days_before_payday: approval)
    described_class.call(end_date: Date.parse(end_date), pay_date: Date.parse(pay_date), schedule: schedule,
      **overrides.transform_values { |value| value && Date.parse(value) })
  end

  it "defaults to files due 4 and approval due 2 days before payday on Guam business days" do
    result = described_class.call(end_date: Date.new(2026, 12, 4), pay_date: Date.new(2026, 12, 11))

    expect(result).to have_attributes(files_due_on: Date.new(2026, 12, 7), approval_due_on: Date.new(2026, 12, 9),
      pay_date: Date.new(2026, 12, 11), files_due_overridden: false, approval_due_overridden: false, warnings: [])
  end

  it "moves weekend and Guam holiday dates to the prior Guam business day" do
    # Dec 8, 2026 is Our Lady of Camarin Day; Dec 25 is Christmas.
    expect(deadlines(end_date: "2026-12-04", pay_date: "2026-12-11", files: 3).files_due_on).to eq(Date.new(2026, 12, 7))
    christmas = deadlines(end_date: "2026-12-19", pay_date: "2026-12-28")
    expect(christmas.approval_due_on).to eq(Date.new(2026, 12, 24))
    expect(christmas.files_due_on).to eq(Date.new(2026, 12, 24))
    expect(christmas.warnings).to be_empty
  end

  it "clamps 2, 5 and 7 day offsets to the period end and never earlier" do
    expect(deadlines(end_date: "2026-12-07", pay_date: "2026-12-11", files: 2, approval: 2))
      .to have_attributes(files_due_on: Date.new(2026, 12, 9), approval_due_on: Date.new(2026, 12, 9))
    expect(deadlines(end_date: "2026-12-07", pay_date: "2026-12-11", files: 5, approval: 2))
      .to have_attributes(files_due_on: Date.new(2026, 12, 7), approval_due_on: Date.new(2026, 12, 9))
    expect(deadlines(end_date: "2026-12-07", pay_date: "2026-12-11", files: 7, approval: 5))
      .to have_attributes(files_due_on: Date.new(2026, 12, 7), approval_due_on: Date.new(2026, 12, 7))
    # Clamped to the period end even when that day is a holiday.
    expect(deadlines(end_date: "2026-12-08", pay_date: "2026-12-11", files: 7).files_due_on).to eq(Date.new(2026, 12, 8))
  end

  it "keeps end_date <= files_due_on <= approval_due_on <= pay_date for every offset pair" do
    (0..10).each do |files|
      (0..files).each do |approval|
        result = deadlines(end_date: "2026-12-05", pay_date: "2026-12-11", files: files, approval: approval)
        expect([ Date.new(2026, 12, 5), result.files_due_on, result.approval_due_on, result.pay_date ]).to eq(
          [ Date.new(2026, 12, 5), result.files_due_on, result.approval_due_on, result.pay_date ].sort
        ), "files=#{files} approval=#{approval}"
      end
    end
  end

  it "falls back to weekdays with a warning before 2026, including a shift across the year boundary" do
    expect { deadlines(end_date: "2025-12-27", pay_date: "2026-01-02", files: 3, approval: 3) }.not_to raise_error
    boundary = deadlines(end_date: "2025-12-27", pay_date: "2026-01-02", files: 3, approval: 3)
    expect(boundary.files_due_on).to eq(Date.new(2025, 12, 30))
    expect(boundary.warnings).to eq([ described_class.unsupported_year_warning(2025) ])

    # Jan 1, 2026 is a Guam holiday; the prior day is in unsupported 2025.
    crossing = deadlines(end_date: "2025-12-27", pay_date: "2026-01-05", files: 4)
    expect(crossing.files_due_on).to eq(Date.new(2025, 12, 31))
    expect(crossing.warnings).to include(described_class.unsupported_year_warning(2025))

    # Dec 8, 2025 is not checked against Guam holidays for an unsupported year.
    pre = deadlines(end_date: "2025-12-05", pay_date: "2025-12-12")
    expect(pre).to have_attributes(files_due_on: Date.new(2025, 12, 8), approval_due_on: Date.new(2025, 12, 10))
    expect(pre.warnings).to eq([ described_class.unsupported_year_warning(2025) ])
  end

  it "falls back to weekdays with a warning after 2027 without raising" do
    post = deadlines(end_date: "2028-01-08", pay_date: "2028-01-14", files: 6)
    expect(post.files_due_on).to eq(Date.new(2028, 1, 8))
    expect(post.approval_due_on).to eq(Date.new(2028, 1, 12))
    expect(post.warnings).to eq([ described_class.unsupported_year_warning(2028) ])

    # Jan 1, 2028 (Saturday) shifts back into 2027, where Dec 31 is the observed New Year's Day.
    boundary = deadlines(end_date: "2027-12-25", pay_date: "2028-01-03", approval: 2)
    expect(boundary.approval_due_on).to eq(Date.new(2027, 12, 30))
    expect(boundary.warnings).to eq([ described_class.unsupported_year_warning(2028) ])

    # Clamping forward into an unsupported year (2028) after walking into supported 2027 still emits the 2028 warning.
    clamped_boundary = deadlines(end_date: "2028-01-01", pay_date: "2028-01-02")
    expect(clamped_boundary).to have_attributes(files_due_on: Date.new(2028, 1, 1), approval_due_on: Date.new(2028, 1, 1))
    expect(clamped_boundary.warnings).to eq([ described_class.unsupported_year_warning(2028) ])
  end

  it "uses per-period overrides and keeps the other date in order" do
    late_files = deadlines(end_date: "2026-12-04", pay_date: "2026-12-11", files_due_on: "2026-12-10")
    expect(late_files).to have_attributes(files_due_on: Date.new(2026, 12, 10), approval_due_on: Date.new(2026, 12, 10),
      files_due_overridden: true, approval_due_overridden: false)

    early_approval = deadlines(end_date: "2026-12-04", pay_date: "2026-12-11", approval_due_on: "2026-12-04")
    expect(early_approval).to have_attributes(files_due_on: Date.new(2026, 12, 4), approval_due_on: Date.new(2026, 12, 4))

    # An override saved for a later payday stays inside the edited cycle and flags clamping.
    moved = deadlines(end_date: "2026-12-04", pay_date: "2026-12-09", files_due_on: "2026-12-10", approval_due_on: "2026-12-11")
    expect(moved).to have_attributes(
      files_due_on: Date.new(2026, 12, 9), approval_due_on: Date.new(2026, 12, 9),
      files_due_saved_override: Date.new(2026, 12, 10), approval_due_saved_override: Date.new(2026, 12, 11),
      files_due_clamped: true, approval_due_clamped: true
    )

    # Full manual overrides in an unsupported year do not emit computed-date calendar warnings.
    overridden_future = deadlines(end_date: "2028-01-08", pay_date: "2028-01-14",
      files_due_on: "2028-01-10", approval_due_on: "2028-01-12")
    expect(overridden_future.warnings).to eq([])
  end

  it "returns no dates without a payday" do
    result = described_class.call(end_date: Date.new(2026, 12, 4), pay_date: nil)
    expect(result).to have_attributes(files_due_on: nil, approval_due_on: nil, pay_date: nil, warnings: [])
  end
end
