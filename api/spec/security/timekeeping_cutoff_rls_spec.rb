# frozen_string_literal: true

require "rails_helper"

# p3.06 (#879): every cutoff table is company-scoped under enforced RLS as the
# runtime role. Company B's cutoff, acknowledgments and reminder rows are
# invisible in company A's scope, and A cannot write rows for B.
RSpec.describe "Timekeeping cutoff RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org) { create(:organization, slug: "cutoff-rls-#{SecureRandom.hex(4)}") }
  let!(:company_a) { demo_company("a") }
  let!(:company_b) { demo_company("b") }
  let!(:admin) { create(:user, role: :org_admin, organization: org, company: company_a) }
  let!(:employee_b) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_b, department: nil) } }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def demo_company(key)
    create(:company, organization: org, name: "Cutoff RLS #{key.upcase}", payroll_environment: "live", demo: true,
      subdomain_slug: "cutoff-rls-#{key}-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "cutoff-rls-#{key}" })
  end

  it "registers every cutoff table and keeps each one inside its company" do
    tables = %w[timekeeping_cutoffs timekeeping_cutoff_events timekeeping_cutoff_acknowledgements timekeeping_cutoff_reminder_deliveries]
    expect(RlsTables::PROTECTED_TABLES).to include(*tables)

    period_b, cutoff_b = TenantScope.with_company(company_b.id) do
      period = create(:pay_period, company: company_b, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15),
        pay_date: Date.new(2026, 12, 20))
      cutoff = TimekeepingCutoff.create!(company: company_b, pay_period: period, cutoff_source: "override",
        override_cutoff_at: Time.zone.parse("2026-12-17 17:00 +10:00"), notice_version: 1)
      TimekeepingCutoffEvent.create!(company: company_b, timekeeping_cutoff: cutoff, pay_period: period, actor_user: admin,
        action: "change", previous_cutoff_at: cutoff.override_cutoff_at, cutoff_at: cutoff.override_cutoff_at,
        policy_cutoff_at: cutoff.override_cutoff_at, reason: "Fixture", request_id: SecureRandom.uuid, notice_version: 1)
      TimekeepingCutoffAcknowledgement.create!(company: company_b, pay_period: period, notice_version: 1,
        cutoff_at: cutoff.override_cutoff_at, stage: "24h", employee: employee_b, surface: "kiosk", acknowledged_at: Time.current)
      TimekeepingCutoffReminderDelivery.create!(company: company_b, pay_period: period, recipient_user: admin,
        cutoff_at: cutoff.override_cutoff_at, days_before: 2, notice_version: 1, pending_shift_count: 1)
      [ period, cutoff ]
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingCutoff.where(id: cutoff_b.id)).to be_empty
      expect(TimekeepingCutoffEvent.count).to eq(0)
      expect(TimekeepingCutoffAcknowledgement.count).to eq(0)
      expect(TimekeepingCutoffReminderDelivery.count).to eq(0)
      expect {
        TimekeepingCutoffReminderDelivery.transaction(requires_new: true) do
          TimekeepingCutoffReminderDelivery.insert_all([ {
            company_id: company_b.id, pay_period_id: period_b.id, recipient_user_id: admin.id, cutoff_at: Time.current,
            days_before: 1, notice_version: 1, pending_shift_count: 1, status: "pending", attempts: 0,
            created_at: Time.current, updated_at: Time.current
          } ])
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingCutoff.where(id: cutoff_b.id)).to exist
      expect(TimekeepingCutoffEvent.count).to eq(1)
      expect(TimekeepingCutoffAcknowledgement.count).to eq(1)
      expect(TimekeepingCutoffReminderDelivery.count).to eq(1)
    end
  end
end
