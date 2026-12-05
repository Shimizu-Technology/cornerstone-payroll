# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205213100_version_split_shift_employer_attestations")

RSpec.describe VersionSplitShiftEmployerAttestations, :rls, type: :model do
  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "mig.worker@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  def index_names
    connection.indexes(:timekeeping_shift_exceptions).map(&:name)
  end

  it "has the expected v2 directional worker and versioned attestation indexes on fresh schema" do
    names = index_names
    expect(names).to include(described_class::WORKER_REPORT_INDEX.to_s)
    expect(names).to include(described_class::ATTESTATION_V2_INDEX.to_s)
    expect(names).not_to include(described_class::LEGACY_INDEX.to_s)
  end

  it "upgrades legacy #910 reverse-direction worker reports under RLS, permits safe opposite-direction down, and refuses same-direction v2 down before DDL" do
    organization = create(:organization, slug: "mig-split-org-#{SecureRandom.hex(4)}")
    company = create(:company,
      organization: organization,
      name: "Split Migration Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "mig-split-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "mig-split-demo" })
    org_admin = create(:user, role: :org_admin, organization: organization, company: company, name: "Mig Admin")
    employee = TenantScope.as_system(reason: "Migration fixture") { create(:employee, company: company, department: nil) }
    worker = create(:user, role: :portal_employee, organization: organization, company: company, name: "Mig Worker", email: "mig.worker@demo-clock.example")
    link = TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active")
    end

    ApplicationRecord.transaction do
      # Start from the pre-213100 (#910) legacy directional index state
      TenantScope.as_system(reason: "Migration down to legacy state") { migration.suppress_messages { migration.down } }
      expect(index_names).to include(described_class::LEGACY_INDEX.to_s)
      expect(index_names).not_to include(described_class::WORKER_REPORT_INDEX.to_s)
      expect(index_names).not_to include(described_class::ATTESTATION_V2_INDEX.to_s)

      shift_a = nil
      shift_b = nil
      activation = nil
      subject = nil

      TenantScope.with_company(company.id) do
        activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: org_admin, expected_id: nil)
        subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")

        a_in = Time.zone.parse("2026-12-05 06:00:00 +10:00").utc
        a_out = Time.zone.parse("2026-12-05 10:00:00 +10:00").utc
        b_in = Time.zone.parse("2026-12-05 20:00:00 +10:00").utc
        b_out = Time.zone.parse("2026-12-05 22:00:00 +10:00").utc

        shift_a = TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation,
          status: "completed", entry_source: "phone",
          clocked_in_at: a_in, clocked_out_at: a_out,
          clock_in_work_date: Date.new(2026, 12, 5), clock_out_work_date: Date.new(2026, 12, 5),
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam", worked_seconds: 14_400
        )
        shift_b = TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation,
          status: "completed", entry_source: "phone",
          clocked_in_at: b_in, clocked_out_at: b_out,
          clock_in_work_date: Date.new(2026, 12, 5), clock_out_work_date: Date.new(2026, 12, 5),
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam", worked_seconds: 7200
        )

        # Synthetic legacy #910 reverse-direction worker reports (A->B and B->A) plus one employer attestation (A->B)
        v1_meta = {
          "originating_shift_id" => shift_a.id.to_s,
          "originating_shift_clocked_in_at" => a_in.iso8601(6),
          "originating_shift_clocked_out_at" => a_out.iso8601(6),
          "paired_shift_id" => shift_b.id.to_s,
          "paired_shift_clocked_in_at" => b_in.iso8601(6),
          "paired_shift_clocked_out_at" => b_out.iso8601(6)
        }

        TimekeepingShiftException.create!(
          company: company, clock_subject: subject, employee: employee,
          shift: shift_a, related_shift: shift_b, module_switch: activation,
          actor_user: worker, employee_account_link: link,
          exception_type: "split_shift_emergency", authority_kind: "worker_report",
          capture_channel: "phone", work_date: Date.new(2026, 12, 5),
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
          worker_consented: false, employer_consented: false, extraordinary_emergency: true,
          reason: "Legacy forward worker report", evidence_summary: "Ref A",
          client_action_key: "mig-wr-ab", recorded_at: b_out + 1.minute, metadata: v1_meta
        )
        TimekeepingShiftException.create!(
          company: company, clock_subject: subject, employee: employee,
          shift: shift_b, related_shift: shift_a, module_switch: activation,
          actor_user: worker, employee_account_link: link,
          exception_type: "split_shift_emergency", authority_kind: "worker_report",
          capture_channel: "phone", work_date: Date.new(2026, 12, 5),
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
          worker_consented: false, employer_consented: false, extraordinary_emergency: true,
          reason: "Legacy reverse worker report", evidence_summary: "Ref B",
          client_action_key: "mig-wr-ba", recorded_at: b_out + 2.minutes, metadata: v1_meta
        )
        TimekeepingShiftException.create!(
          company: company, clock_subject: subject, employee: employee,
          shift: shift_a, related_shift: shift_b, module_switch: activation,
          actor_user: org_admin, employee_account_link: nil,
          exception_type: "split_shift_emergency", authority_kind: "employer_attestation",
          capture_channel: "employer_review", work_date: Date.new(2026, 12, 5),
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
          worker_consented: false, employer_consented: true, extraordinary_emergency: true,
          reason: "Legacy employer attestation v1", evidence_summary: "Ref E1",
          client_action_key: "mig-att-ab-v1", recorded_at: b_out + 3.minutes, metadata: v1_meta
        )
      end

      # 1. Upgrade under RLS preserves ALL 3 retained rows including reverse-direction worker reports!
      TenantScope.as_system(reason: "Migration up under RLS") { migration.suppress_messages { migration.up } }
      expect(index_names).to include(described_class::WORKER_REPORT_INDEX.to_s)
      expect(index_names).to include(described_class::ATTESTATION_V2_INDEX.to_s)
      expect(index_names).not_to include(described_class::LEGACY_INDEX.to_s)

      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftException.where(company_id: company.id).count).to eq(3)

        # 2. Safe opposite-direction employer attestation (B->A with updated v2 metadata):
        # legacy directional index CAN hold both (A->B) and (B->A), so down MUST succeed!
        v2_meta = {
          "originating_shift_id" => shift_a.id.to_s,
          "originating_shift_clocked_in_at" => shift_a.clocked_in_at.utc.iso8601(6),
          "originating_shift_clocked_out_at" => shift_a.clocked_out_at.utc.iso8601(6),
          "paired_shift_id" => shift_b.id.to_s,
          "paired_shift_clocked_in_at" => shift_b.clocked_in_at.utc.iso8601(6),
          "paired_shift_clocked_out_at" => (shift_b.clocked_out_at + 15.minutes).utc.iso8601(6)
        }
        TimekeepingShiftException.create!(
          company: company, clock_subject: subject, employee: employee,
          shift: shift_b, related_shift: shift_a, module_switch: activation,
          actor_user: org_admin, employee_account_link: nil,
          exception_type: "split_shift_emergency", authority_kind: "employer_attestation",
          capture_channel: "employer_review", work_date: Date.new(2026, 12, 5),
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
          worker_consented: false, employer_consented: true, extraordinary_emergency: true,
          reason: "Opposite-direction employer attestation v2", evidence_summary: "Ref E2",
          client_action_key: "mig-att-ba-v2", recorded_at: shift_b.clocked_out_at + 4.minutes, metadata: v2_meta
        )
      end

      TenantScope.as_system(reason: "Safe opposite-direction migration down") { migration.suppress_messages { migration.down } }
      expect(index_names).to include(described_class::LEGACY_INDEX.to_s)
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftException.where(company_id: company.id).count).to eq(4)
      end

      # 3. Re-upgrade, then add a SAME-direction v2 employer attestation (A->B):
      # down MUST refuse with IrreversibleMigration BEFORE any DDL!
      TenantScope.as_system(reason: "Re-upgrade to v2") { migration.suppress_messages { migration.up } }
      TenantScope.with_company(company.id) do
        v3_meta = {
          "originating_shift_id" => shift_a.id.to_s,
          "originating_shift_clocked_in_at" => shift_a.clocked_in_at.utc.iso8601(6),
          "originating_shift_clocked_out_at" => shift_a.clocked_out_at.utc.iso8601(6),
          "paired_shift_id" => shift_b.id.to_s,
          "paired_shift_clocked_in_at" => shift_b.clocked_in_at.utc.iso8601(6),
          "paired_shift_clocked_out_at" => (shift_b.clocked_out_at + 30.minutes).utc.iso8601(6)
        }
        TimekeepingShiftException.create!(
          company: company, clock_subject: subject, employee: employee,
          shift: shift_a, related_shift: shift_b, module_switch: activation,
          actor_user: org_admin, employee_account_link: nil,
          exception_type: "split_shift_emergency", authority_kind: "employer_attestation",
          capture_channel: "employer_review", work_date: Date.new(2026, 12, 5),
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
          worker_consented: false, employer_consented: true, extraordinary_emergency: true,
          reason: "Same-direction employer attestation v3", evidence_summary: "Ref E3",
          client_action_key: "mig-att-ab-v3", recorded_at: shift_b.clocked_out_at + 5.minutes, metadata: v3_meta
        )
      end

      expect do
        TenantScope.as_system(reason: "Refusal migration down") do
          ApplicationRecord.transaction(requires_new: true) do
            migration.suppress_messages { migration.down }
          end
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /legacy directional unique index/)

      # Verify NO DDL ran when refused
      expect(index_names).to include(described_class::WORKER_REPORT_INDEX.to_s)
      expect(index_names).to include(described_class::ATTESTATION_V2_INDEX.to_s)
      expect(index_names).not_to include(described_class::LEGACY_INDEX.to_s)

      raise ActiveRecord::Rollback
    end
  end
end
