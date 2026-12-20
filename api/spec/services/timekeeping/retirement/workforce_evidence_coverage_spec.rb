# frozen_string_literal: true

require "rails_helper"

# p5.01 (#897): a hold reaches every retained record it should, whether or
# not a later snapshot was mapped or converted: a worker hold through the
# company-wide worker mapping, a date hold through any dated original record,
# pay documents, exclusions and overnight Guam work included.
RSpec.describe "Retained workforce evidence hold coverage (p5.01)" do
  include WorkforceEvidenceHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(name: "Hold Coverage Demo", organization: organization) }
  let(:owner) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_p501c_owner") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15),
      pay_date: Date.new(2026, 11, 20), status: "draft")
  end
  let!(:first_snapshot) { retained_workforce_evidence!(company: company, owner: owner, employee: ana, pay_period: pay_period) }
  let(:authorize) { ->(_locked) { owner } }
  let(:retention) { Timekeeping::Retirement::WorkforceEvidenceRetention.new(company: company) }

  # A later export, imported but never mapped again or converted.
  def later_snapshot!(records, key:)
    import_history!(company, owner, records, key: key, exported_at: "2027-02-20T09:00:00Z")
  end

  # Whether a hold of this scope, placed alone and rolled back, is the one
  # hold covering the snapshot.
  def holds_over(snapshot, **scope)
    covered = nil
    ActiveRecord::Base.transaction(requires_new: true) do
      hold = retention.place_hold!(authorize: authorize, reason: "Litigation hold for this coverage check", **scope)
      covered = retention.covering_holds(snapshot).map(&:id) == [ hold[:id] ]
      raise ActiveRecord::Rollback
    end
    covered
  end

  it "holds a later snapshot of a mapped worker by the company-wide mapping, with no mapping or conversion in that snapshot (P1-1)" do
    later = later_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
      bundle_record("time_entry", aire_time_entry(601, user_id: 11, work_date: "2027-01-12"))
    ], key: "aire-later-worker")
    TenantScope.with_company(company.id) do
      expect(ExternalWorkforceIdentityMapping.where(snapshot_id: later.id)).to be_empty
      expect(ExternalWorkforceStatementRecord.where(external_workforce_snapshot_id: later.id)).to be_empty
    end

    expect(holds_over(later, scope_kind: "employee", employee_id: ana.id)).to be(true)
    other = create(:employee, company: company, first_name: "Ben", last_name: "Else")
    expect(holds_over(later, scope_kind: "employee", employee_id: other.id)).to be(false)
  end

  it "holds a worker's time entry in a later snapshot that carries no worker row of its own (P1-1)" do
    later = later_snapshot!([ bundle_record("time_entry", aire_time_entry(602, user_id: 11, work_date: "2027-01-13")) ], key: "aire-later-entry")
    expect(holds_over(later, scope_kind: "employee", employee_id: ana.id)).to be(true)
  end

  it "holds an unconverted pay document period and an unconverted batch exclusion by their dates (P1-2)" do
    later = later_snapshot!([
      bundle_record("pay_document_item", aire_pay_document_item(902, pay_document_delivery_id: 901, reference: "stmt-later",
        document_date: "2027-01-20", period_start: "2027-01-01", period_end: "2027-01-15")),
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(903, payroll_batch_id: 1, source_user_id: 11)
        .merge("snapshot" => { "work_date" => "2027-02-10" }))
    ], key: "aire-later-paydocs")

    expect(holds_over(later, scope_kind: "date_range", covers_from: "2027-01-05", covers_through: "2027-01-05")).to be(true)
    expect(holds_over(later, scope_kind: "date_range", covers_from: "2027-02-10", covers_through: "2027-02-10")).to be(true)
    expect(holds_over(later, scope_kind: "date_range", covers_from: "2027-03-01", covers_through: "2027-03-31")).to be(false)
  end

  it "holds overnight Guam work that crosses into the hold's first day (P1-2)" do
    # 12:00 and 20:00 UTC are 22:00 and 06:00 in Guam: the work starts on
    # December 31 and ends on January 1.
    overnight = aire_time_entry(701, user_id: 11, work_date: "2026-12-31")
      .merge("clock_in_at" => nil, "clock_out_at" => nil, "start_time" => "12:00:00", "end_time" => "20:00:00")
    later = later_snapshot!([ bundle_record("time_entry", overnight) ], key: "aire-later-overnight")

    expect(holds_over(later, scope_kind: "date_range", covers_from: "2027-01-01", covers_through: "2027-01-05")).to be(true)
    expect(holds_over(later, scope_kind: "date_range", covers_from: "2027-01-02", covers_through: "2027-01-05")).to be(false)
    expect(Timekeeping::Retirement::WorkforceEvidenceDates.span(overnight)).to eq([ Date.new(2026, 12, 31), Date.new(2027, 1, 1) ])
  end

  it "holds overnight work whose clock times sit on a placeholder date, as AIRE's interval reads them (P1-2)" do
    overnight = aire_time_entry(702, user_id: 11, work_date: "2026-12-31")
      .merge("clock_in_at" => nil, "clock_out_at" => nil, "start_time" => "2000-01-01T12:00:00.000Z", "end_time" => "2000-01-01T20:00:00.000Z")
    later = later_snapshot!([ bundle_record("time_entry", overnight) ], key: "aire-later-placeholder")

    expect(Timekeeping::Retirement::WorkforceEvidenceDates.span(overnight)).to eq([ Date.new(2026, 12, 31), Date.new(2027, 1, 1) ])
    expect(holds_over(later, scope_kind: "date_range", covers_from: "2027-01-01", covers_through: "2027-01-01")).to be(true)
    # The placeholder date never dates the work.
    expect(holds_over(later, scope_kind: "date_range", covers_from: "2000-01-01", covers_through: "2000-01-01")).to be(false)
  end

  it "holds an unconverted entry whose clock-in and clock-out surround the hold's dates" do
    long = aire_time_entry(703, user_id: 11, work_date: "2027-01-01")
      .merge("clock_in_at" => "2027-01-01T00:00:00.000Z", "clock_out_at" => "2027-01-05T00:00:00.000Z")
    later = later_snapshot!([ bundle_record("time_entry", long) ], key: "aire-later-surround")

    expect(holds_over(later, scope_kind: "date_range", covers_from: "2027-01-03", covers_through: "2027-01-03")).to be(true)
    expect(holds_over(later, scope_kind: "date_range", covers_from: "2027-01-07", covers_through: "2027-01-07")).to be(false)
  end

  it "keeps every record whose dates fall either side of a hold in the SQL prefilter, as the exact check does" do
    split = aire_pay_document_item(907, pay_document_delivery_id: 901, reference: "stmt-split",
      document_date: "2026-10-19", period_start: "2026-10-05", period_end: "2026-10-19").merge("snapshot" => { "source_work_date" => "2026-10-01" })
    later = later_snapshot!([ bundle_record("pay_document_item", split) ], key: "aire-later-split")
    from = Date.new(2026, 10, 3)
    expect(Timekeeping::Retirement::WorkforceEvidenceDates.overlaps?(split, from, from)).to be(true)
    candidates = TenantScope.with_company(company.id) do
      ExternalWorkforceSnapshotRecord.where(snapshot_id: later.id).where(Timekeeping::Retirement::WorkforceEvidenceDates.candidate_sql(from, from)).count
    end
    expect(candidates).to eq(1)
    expect(holds_over(later, scope_kind: "date_range", covers_from: "2026-10-03", covers_through: "2026-10-03")).to be(true)
    expect(holds_over(later, scope_kind: "date_range", covers_from: "2026-10-21", covers_through: "2026-10-21")).to be(false)
  end

  it "holds by a worker only within the worker hold's dates, when it has them" do
    expect(holds_over(first_snapshot, scope_kind: "employee", employee_id: ana.id)).to be(true)
    expect(holds_over(first_snapshot, scope_kind: "employee", employee_id: ana.id, covers_from: "2026-11-01", covers_through: "2026-11-30"))
      .to be(true)
    expect(holds_over(first_snapshot, scope_kind: "employee", employee_id: ana.id, covers_from: "2025-01-01", covers_through: "2025-01-31"))
      .to be(false)
  end

  it "runs retention from the latest day a snapshot's records name when it outlasts the export" do
    later = later_snapshot!([
      bundle_record("pay_document_item", aire_pay_document_item(905, pay_document_delivery_id: 901, reference: "stmt-future",
        document_date: "2030-06-30", period_start: "2030-06-01", period_end: "2030-06-15"))
    ], key: "aire-later-future")
    retain_until = retention.retain_until(later)
    expect(retain_until).to be > later.completed_at + described_retention
    expect(retain_until.in_time_zone("Pacific/Guam").to_date).to eq(Date.new(2034, 6, 30))
    expect(retention.retain_until(first_snapshot)).to eq(first_snapshot.completed_at + described_retention)
  end

  it "runs retention from the latest valid date, never a malformed one, with no extra day for a calendar date" do
    later = later_snapshot!([
      bundle_record("pay_document_item", aire_pay_document_item(906, pay_document_delivery_id: 901, reference: "stmt-malformed",
        document_date: "2030-06-15", period_start: "2030-06-01", period_end: "2030-06-15").merge("pay_date" => "2031-99-99"))
    ], key: "aire-later-malformed")
    retain_until = retention.retain_until(later).in_time_zone("Pacific/Guam")
    expect(retain_until.to_date).to eq(Date.new(2034, 6, 15))
    expect(retain_until).to eq(Time.find_zone("Pacific/Guam").local(2030, 6, 15).end_of_day + described_retention)
  end

  def described_retention
    Timekeeping::Retirement::WorkforceEvidenceRetention::RETENTION_PERIOD
  end

  it "keeps an expiration refused while such a hold is active (P1-2)" do
    later = later_snapshot!([
      bundle_record("pay_document_item", aire_pay_document_item(904, pay_document_delivery_id: 901, reference: "stmt-held",
        period_start: "2027-01-01", period_end: "2027-01-15"))
    ], key: "aire-later-expire")
    past = Timekeeping::Retirement::WorkforceEvidenceRetention.new(company: company, now: later.completed_at + 5.years)
    hold = past.place_hold!(authorize: authorize, scope_kind: "date_range", covers_from: "2027-01-10", covers_through: "2027-01-10",
      reason: "Wage claim over the January period")
    expect { past.expire!(authorize: authorize, snapshot_id: later.id) }.to raise_error(ExternalWorkforceHistory::Error) { |error|
      expect(error.code).to eq("evidence_on_hold")
      expect(error.details).to eq(hold_ids: [ hold[:id] ])
    }
  end

  describe Timekeeping::Retirement::WorkforceEvidenceDates do
    it "reads dates, Guam instants, nested snapshots and ranges, and ignores times of day and timestamps" do
      expect(described_class.span({ "work_date" => "2026-11-03", "clock_in_at" => "2026-11-03T22:00:00.000Z",
        "clock_out_at" => "2026-11-04T06:30:00.000Z", "created_at" => "2030-01-01T00:00:00Z" }))
        .to eq([ Date.new(2026, 11, 3), Date.new(2026, 11, 4) ])
      expect(described_class.span({ "snapshot" => { "source_work_date" => "2026-10-01" }, "period_start" => "2026-10-05",
        "period_end" => "2026-10-19" })).to eq([ Date.new(2026, 10, 1), Date.new(2026, 10, 19) ])
      expect(described_class.span({ "start_time" => "22:00:00", "description" => "2026-01-01" })).to be_nil
      # Work ending exactly at Guam midnight stays on its own day.
      expect(described_class.span({ "work_date" => "2026-12-31", "start_time" => "06:00:00", "end_time" => "14:00:00" }))
        .to eq([ Date.new(2026, 12, 31), Date.new(2026, 12, 31) ])
    end
  end
end
