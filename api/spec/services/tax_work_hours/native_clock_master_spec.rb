# frozen_string_literal: true

require "rails_helper"

# p4.05 (#997): once an organization's Tax Practice timekeeping master is on,
# the legacy Tax work hours feed never replaces its hours.
RSpec.describe "Tax work hours with the Tax Practice timekeeping master on" do
  let(:organization) { create(:organization) }
  let(:admin) { create(:user, organization: organization, role: :org_admin) }
  let(:november) { [ Date.new(2026, 11, 1), Date.new(2026, 11, 30) ] }
  let(:feed_payload) do
    { "schema_version" => "1.0", "generated_at" => "2026-11-30T01:00:00Z", "counts" => {},
      "rows" => [ { "tax_user_id" => 12, "email" => "staff@example.test", "work_date" => "2026-11-02", "client_id" => 345,
                    "client_name" => "Example Co", "unassigned" => false, "hours" => 8, "minutes" => 480, "approval_state" => "approved" } ] }
  end

  def import!
    WorkHourImport.create!(organization: organization, range_start: november.first, range_end: november.last,
                           lease_expires_at: 15.minutes.from_now)
  end

  def kept_row!
    previous = WorkHourImport.create!(organization: organization, range_start: november.first, range_end: november.last,
                                      status: "succeeded", finished_at: 1.day.ago)
    WorkHourRow.create!(organization: organization, work_hour_import: previous, tax_user_id: 12, work_date: Date.new(2026, 11, 2),
                        tax_client_id: 345, client_name: "Example Co", hours: 3, approval_state: "approved")
  end

  it "imports as before while the switch is off" do
    feed = instance_double(TaxWorkHours::Client)
    allow(feed).to receive(:fetch).and_return(feed_payload)

    result = TaxWorkHours::Importer.call(import!, client: feed)
    expect(result.status).to eq("succeeded")
    expect(WorkHourRow.pluck(:hours)).to eq([ 8.to_d ])
  end

  it "fails the import before asking Tax anything and keeps the stored hours" do
    kept_row!
    native_clock_master_on!(organization)
    feed = instance_double(TaxWorkHours::Client)
    allow(feed).to receive(:fetch)

    result = TaxWorkHours::Importer.call(import!, client: feed)
    expect(result).to have_attributes(status: "failed", error_code: "native_clock_master")
    expect(result.error_message).to include("no longer refreshed from Cornerstone Tax")
    expect(feed).not_to have_received(:fetch)
    expect(WorkHourRow.pluck(:hours)).to eq([ 3.to_d ])
  end

  it "refuses to save hours fetched while the switch was turned on" do
    kept_row!
    feed = instance_double(TaxWorkHours::Client)
    allow(feed).to receive(:fetch) do
      native_clock_master_on!(organization)
      feed_payload
    end

    result = TaxWorkHours::Importer.call(import!, client: feed)
    expect(result).to have_attributes(status: "failed", error_code: "native_clock_master")
    expect(WorkHourRow.pluck(:hours)).to eq([ 3.to_d ])
  end

  it "leaves a switched-over organization out of the nightly refresh" do
    switched = create(:organization)
    [ organization, switched ].each do |org|
      practice = create(:company, organization: org)
      ClientProfitabilitySetting.create!(organization: org, practice_company: practice)
    end
    native_clock_master_on!(switched)
    allow(TaxWorkHours::Configuration).to receive(:current)
      .and_return(TaxWorkHours::Configuration.new(base_url: "https://tax.example.test", secret: "test-secret-value"))
    imported = []
    allow(TaxWorkHours::Importer).to receive(:call) { |import| imported << import.organization_id }

    TaxWorkHoursNightlyRefreshJob.perform_now(today: Date.new(2026, 12, 10))
    expect(imported).to eq([ organization.id ])
    expect(WorkHourImport.where(organization_id: switched.id)).to be_empty
  end
end
