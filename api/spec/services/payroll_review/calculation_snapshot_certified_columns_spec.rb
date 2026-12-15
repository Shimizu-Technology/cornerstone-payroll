# frozen_string_literal: true

require "rails_helper"

# CP-1.3a money review round 1: the certified payroll paycheck columns are nil
# on every paycheck without certified pay, so a review snapshot taken before
# they existed keeps its checksum.
RSpec.describe PayrollReview::CalculationSnapshot do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:run) { weekly_run!(company) }
  let(:certified_fields) { %w[certified_calculated_at certified_calculated_switch_id] }

  def item_snapshot = described_class.new(pay_period: run.reload).call.fetch(:snapshot).fetch("payroll_items").sole

  it "leaves the unset certified columns out of an ordinary paycheck's snapshot" do
    certified_calculate!(run, joaquin!(company), hours_worked: 40)
    expect(item_snapshot.keys & certified_fields).to be_empty
  end

  it "keeps them on a certified paycheck" do
    open_certified_switch!(company, admin)
    j2 = j2_setup!(company, admin)
    worker = joaquin!(company)
    certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] })
    certified_calculate!(run, worker)
    expect(item_snapshot.slice(*certified_fields).values).to all(be_present)
  end
end
