# frozen_string_literal: true

require "rails_helper"

# ops/local-prod/walkthrough_check.sh's check: 0 when the walkthrough's pay run
# is not on a payment release hold, 1 when it is held or missing.
RSpec.describe LocalProd::WalkthroughCheck do
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company, organization: organization, payroll_environment: "live", demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "walkthrough-kitchen" })
  end
  let(:employee) { create(:employee, company: company) }
  let(:out) { StringIO.new }

  def run!(pay_date, **attributes)
    create(:pay_period, :committed, company: company, run_purpose: "regular", pay_date: pay_date,
      start_date: pay_date - 19, end_date: pay_date - 6, **attributes).tap do |period|
      create(:payroll_item, pay_period: period, employee: employee, company: company, payment_delivery_method: "paper_check",
        gross_pay: 100, net_pay: 90)
    end
  end

  def check(key: "walkthrough-kitchen", pay_date: nil)
    described_class.new(company_key: key, pay_date: pay_date, out: out).call
  end

  it "passes the latest committed regular run when it isn't held" do
    run!(Date.new(2026, 10, 30))
    latest = run!(Date.new(2026, 11, 13))

    expect(check).to eq(0)
    expect(out.string).to include("RUN company=walkthrough-kitchen company_id=#{company.id} pay_period=#{latest.id}")
    expect(out.string).to include("pay_date=2026-11-13 paper_checks=1")
    expect(out.string).to include("HOLD none")
  end

  it "fails a run on the unsealed payment hold and names the hold" do
    period = run!(Date.new(2026, 11, 13))
    TenantScope.with_company(company.id) { TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee") }

    expect(check(pay_date: period.pay_date)).to eq(1)
    expect(out.string).to include("HOLD #{PayrollSourceFreshness::UNSEALED_RELEASE_MESSAGE}")
  end

  it "fails a missing company or pay date, and never picks a voided run" do
    expect(check(key: "no-such-demo")).to eq(1)
    expect(out.string).to include("RUN missing company=no-such-demo")

    run!(Date.new(2026, 11, 13), correction_status: "voided", voided_at: Time.current, void_reason: "Wrong week")
    expect(check).to eq(1)
    expect(check(pay_date: Date.new(2026, 11, 13))).to eq(1)
    expect(out.string).to include("(no committed regular pay run)")
  end
end
