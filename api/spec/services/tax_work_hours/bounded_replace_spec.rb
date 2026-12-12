# frozen_string_literal: true

require "rails_helper"

# p2.07: Tax refreshes once the practice company uses Payroll's own time.
RSpec.describe TaxWorkHours::Importer, "bounded by native-time switch dates" do
  let(:practice) { create(:company, name: "Cornerstone") }
  let(:organization) { practice.organization }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: practice) }
  let(:december) { [ Date.new(2026, 12, 1), Date.new(2026, 12, 31) ] }

  def row(tax_user_id, work_date, hours: 2, client_id: 345)
    { "tax_user_id" => tax_user_id, "email" => "user#{tax_user_id}@example.com", "work_date" => work_date, "client_id" => client_id,
      "client_name" => "Example Co", "system_kind" => nil, "unassigned" => false, "category_id" => 3, "category" => "Bookkeeping",
      "task_id" => nil, "task" => nil, "period_type" => nil, "period_start" => nil, "period_label" => nil, "hours" => hours,
      "minutes" => hours * 60, "entry_ids" => [ 1 ], "approval_state" => "approved" }
  end

  def payload(rows, coverage: nil)
    { "schema_version" => "1.0", "generated_at" => "2026-12-31T01:00:00Z", "rows" => rows,
      "counts" => { "pending_entries" => 0, "denied_entries" => 0, "open_clock_entries" => 0 } }.merge(coverage ? { "coverage" => coverage } : {})
  end

  class BoundedFeed
    def initialize(&block)
      @block = block
    end

    def fetch(start_date:, end_date:)
      @block.call(start_date, end_date)
    end
  end

  def refresh!(rows = nil, coverage: nil, &block)
    import = WorkHourImport.create!(organization: organization, range_start: december.first, range_end: december.last,
                                    lease_expires_at: 15.minutes.from_now)
    feed = BoundedFeed.new { block ? block.call : payload(rows, coverage: coverage) }
    described_class.call(import, client: feed)
  end

  def stored
    WorkHourRow.where(organization_id: organization.id).order(:tax_user_id, :work_date).pluck(:tax_user_id, :work_date, :hours)
               .map { |tax_user_id, date, hours| [ tax_user_id, date.iso8601, hours.to_i ] }
  end

  def switch_date!(tax_user_id, effective_on)
    TenantScope.with_company(practice.id) do
      TimekeepingTimeAuthorityBoundary.create!(company: practice, subject_kind: tax_user_id ? "tax_user" : "company", tax_user_id: tax_user_id,
                                               effective_on: effective_on, reason: "Moved to the Payroll clock", set_by_user: admin)
    end
  end

  before { ClientProfitabilitySetting.create!(organization: organization, practice_company: practice) }

  it "replaces everything in the range, exactly as before, while the practice company isn't on Payroll time" do
    expect(refresh!([ row(12, "2026-12-02"), row(13, "2026-12-02") ]).status).to eq("succeeded")
    import = refresh!([ row(12, "2026-12-03") ])

    expect(stored).to eq([ [ 12, "2026-12-03", 2 ] ])
    expect(import.reconciliation).to eq({})
    expect(import.as_status_json).not_to have_key(:reconciliation)
  end

  it "keeps replacing everything while the only sign of Payroll time is Tax staff time imported before the cutover" do
    allow(TimekeepingHistoryEntryRevision).to receive(:exists?).and_return(true)
    expect(ClientProfitability::TimeAuthority.new(practice)).to be_active
    refresh!([ row(12, "2026-12-02"), row(13, "2026-12-02") ])
    import = refresh!([ row(12, "2026-12-03") ])

    expect(stored).to eq([ [ 12, "2026-12-03", 2 ] ])
    expect(import.reconciliation).to eq({})
  end

  it "bounds a refresh once Payroll clock sessions exist, even before any switch date" do
    refresh!([ row(12, "2026-12-02"), row(13, "2026-12-02") ])
    allow_any_instance_of(ClientProfitability::TimeAuthority).to receive(:native_time?).and_return(true) # rubocop:disable RSpec/AnyInstance
    import = refresh!([ row(12, "2026-12-03") ])

    expect(import.reconciliation).to include("mode" => "bounded")
    expect(stored).to eq([ [ 12, "2026-12-03", 2 ], [ 13, "2026-12-02", 2 ] ])
  end

  context "once someone has a switch date" do
    before do
      refresh!([ row(12, "2026-12-02"), row(12, "2026-12-09", hours: 7), row(13, "2026-12-09", hours: 4), row(14, "2026-12-04", hours: 3) ])
      switch_date!(12, Date.new(2026, 12, 8))
    end

    it "never saves Tax hours into a moved person's Payroll interval, and keeps an unmoved person's same-day hours" do
      import = refresh!([ row(12, "2026-12-02", hours: 1), row(12, "2026-12-09", hours: 9), row(12, "2026-12-10", hours: 6),
                          row(13, "2026-12-09", hours: 5), row(14, "2026-12-04", hours: 3) ])

      expect(stored).to eq([ [ 12, "2026-12-02", 1 ], [ 12, "2026-12-09", 7 ], [ 13, "2026-12-09", 5 ], [ 14, "2026-12-04", 3 ] ])
      expect(import.reconciliation).to include(
        "mode" => "bounded", "replaced_rows" => 3, "inserted_rows" => 3,
        "kept_after_switch" => [ { "tax_user_id" => 12, "rows" => 1, "hours" => "7.0", "from" => "2026-12-09", "through" => "2026-12-09" } ],
        "held_after_switch" => [ { "tax_user_id" => 12, "rows" => 2, "hours" => "15.0", "from" => "2026-12-09", "through" => "2026-12-10" } ]
      )
      expect(import.as_status_json[:reconciliation]).to include("mode" => "bounded")
    end

    it "keeps earlier hours for someone the refresh left out, unless it proves complete coverage for them" do
      # Tax's feed picks people by today's role: Benjo (13) left, Ky (14) is now a client.
      import = refresh!([ row(12, "2026-12-02") ])
      expect(stored).to eq([ [ 12, "2026-12-02", 2 ], [ 12, "2026-12-09", 7 ], [ 13, "2026-12-09", 4 ], [ 14, "2026-12-04", 3 ] ])
      expect(import.reconciliation["kept_absent"].map { |entry| entry.slice("tax_user_id", "rows", "hours") }).to eq([
        { "tax_user_id" => 13, "rows" => 1, "hours" => "4.0" }, { "tax_user_id" => 14, "rows" => 1, "hours" => "3.0" }
      ])

      import = refresh!([ row(12, "2026-12-02") ], coverage: { "complete_user_ids" => [ 14, "15", -1 ] })
      expect(stored).to eq([ [ 12, "2026-12-02", 2 ], [ 12, "2026-12-09", 7 ], [ 13, "2026-12-09", 4 ] ])
      expect(import.reconciliation).to include("complete_user_ids" => [ 14 ])
    end

    it "stores the same rows when the same refresh runs again, and records each run" do
      rows = [ row(12, "2026-12-02"), row(12, "2026-12-09", hours: 9), row(13, "2026-12-09", hours: 4) ]
      first = refresh!(rows)
      after_first = stored
      second = refresh!(rows)

      expect(stored).to eq(after_first)
      expect([ first.reconciliation["inserted_rows"], second.reconciliation["inserted_rows"] ]).to eq([ 2, 2 ])
      expect(WorkHourImport.where(organization_id: organization.id).where.not(reconciliation: {}).count).to eq(2)
    end

    it "is bounded by a switch date set while the refresh was already fetching" do
      import = refresh! do
        # Set while this refresh's request to Tax is in flight, after it was
        # queued and claimed: only the check under the lock at save sees it.
        switch_date!(13, Date.new(2026, 12, 9))
        payload([ row(13, "2026-12-09", hours: 8), row(13, "2026-12-05", hours: 1) ])
      end

      expect(import.status).to eq("succeeded")
      expect(stored).to include([ 13, "2026-12-09", 4 ], [ 13, "2026-12-05", 1 ])
      expect(stored).not_to include([ 13, "2026-12-09", 8 ])
      expect(import.reconciliation["held_after_switch"].map { |entry| entry["tax_user_id"] }).to eq([ 13 ])
    end
  end
end

RSpec.describe TaxWorkHoursNightlyRefreshJob, "bounded by native-time switch dates" do
  let(:practice) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, organization: practice.organization, company: practice) }

  def switch_date!(effective_on, tax_user_id: nil)
    TenantScope.with_company(practice.id) do
      TimekeepingTimeAuthorityBoundary.create!(company: practice, subject_kind: tax_user_id ? "tax_user" : "company", tax_user_id: tax_user_id,
                                               effective_on: effective_on, reason: "Moved", set_by_user: admin)
    end
  end

  before do
    ClientProfitabilitySetting.create!(organization: practice.organization, practice_company: practice)
    allow(TaxWorkHours::Configuration).to receive(:current)
      .and_return(TaxWorkHours::Configuration.new(base_url: "https://tax.example.test", secret: "x"))
    allow(TaxWorkHours::Importer).to receive(:call)
  end

  it "stops the day before the last switch date, keeping anyone who switches later on Tax until then" do
    switch_date!(Date.new(2026, 12, 1))
    switch_date!(Date.new(2026, 12, 16), tax_user_id: 13)
    described_class.perform_now(today: Date.new(2026, 12, 21))
    expect(WorkHourImport.last).to have_attributes(range_start: Date.new(2026, 11, 1), range_end: Date.new(2026, 12, 15))
  end

  it "skips an organization with nobody left on Tax for the nightly range" do
    switch_date!(Date.new(2026, 10, 1))
    expect { described_class.perform_now(today: Date.new(2026, 12, 21)) }.not_to change(WorkHourImport, :count)
    expect(TaxWorkHours::Importer).not_to have_received(:call)
  end

  it "keeps the full range while only some people have their own date" do
    switch_date!(Date.new(2026, 12, 1), tax_user_id: 12)
    described_class.perform_now(today: Date.new(2026, 12, 21))
    expect(WorkHourImport.last).to have_attributes(range_start: Date.new(2026, 11, 1), range_end: Date.new(2026, 12, 21))
  end
end
