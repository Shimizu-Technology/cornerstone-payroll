# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayPeriodWorksheetDrafts, ".with_lock" do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let!(:period) { create(:pay_period, company: company) }

  def locking_queries
    queries = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      queries << sql unless payload[:name] == "SCHEMA" || sql.start_with?("BEGIN", "COMMIT", "SAVEPOINT", "RELEASE")
    end
    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    [ queries, result ]
  end

  it "takes Organization -> Company -> the payroll.firm_ops switch -> the run, and yields the switch state" do
    activation = CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: actor)

    queries, firm_ops_on = locking_queries { described_class.with_lock(period) { |drafts| drafts.firm_ops_on? } }

    expect(firm_ops_on).to be(true)
    org = queries.index { |sql| sql.include?('"organizations"') && sql.include?("FOR SHARE") }
    company_lock = queries.index { |sql| sql.include?('"companies"') && sql.include?("FOR UPDATE") }
    switch = queries.index { |sql| sql.include?('"company_module_switches"') && sql.include?("FOR SHARE") }
    run = queries.index { |sql| sql.include?('"pay_periods"') && sql.include?("FOR UPDATE") }
    expect([ org, company_lock, switch, run ]).to all(be_present)
    expect(org).to be < company_lock
    expect(company_lock).to be < switch
    expect(switch).to be < run

    activation.update!(turned_off_at: Time.current, turned_off_by: actor, off_reason: "Synthetic off")
    expect(described_class.with_lock(period, lock: "FOR NO KEY UPDATE") { |drafts| drafts.firm_ops_on? }).to be(false)
  end

  it "bumps the revision without touching evidence digests or audit-safe fields" do
    digest = PriorProviderHistory::SourceAdapter.digest(period)
    described_class.with_lock(period) { period.bump_worksheet_revision! }
    expect(period.reload.worksheet_revision).to eq(1)
    expect(PriorProviderHistory::SourceAdapter.digest(period)).to eq(digest)
    expect(AuditRecordSnapshot::SAFE_FIELDS.fetch("PayPeriod")).not_to include("worksheet_revision")
  end
end
