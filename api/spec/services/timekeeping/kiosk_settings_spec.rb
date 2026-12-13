# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::KioskSettings, type: :service do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, demo: true) }
  let(:admin) { create(:user, :super_admin, organization: organization, company: company) }

  describe ".for and pairing_duration_days validation" do
    it "defaults pairing_duration_days to 90 when no settings row exists" do
      TenantScope.with_company(company.id) do
        value = described_class.for(company)
        expect(value.pairing_duration_days).to eq(90)
        expect(value.persisted).to be(false)
      end
    end

    it "accepts 30, 90, 180, and 365 days and rejects invalid or infinite values" do
      TenantScope.with_company(company.id) do
        setting = TimekeepingKioskSetting.create!(company: company, identification_mode: "pin_only")
        expect(setting.pairing_duration_days).to eq(90)

        [ 30, 90, 180, 365 ].each do |days|
          setting.update!(pairing_duration_days: days)
          expect(described_class.for(company).pairing_duration_days).to eq(days)
        end

        [ 0, -1, nil, 999, 60 ].each do |invalid|
          setting.pairing_duration_days = invalid
          expect(setting).not_to be_valid
          expect(setting.errors[:pairing_duration_days]).to be_present
        end
      end
    end
  end

  describe ".ensure_demo_pin_only!" do
    it "creates a pin_only settings row when none exists" do
      TenantScope.with_company(company.id) do
        expect(described_class.ensure_demo_pin_only!(company)).to eq(:created)
        setting = TimekeepingKioskSetting.find_by!(company_id: company.id)
        expect(setting.identification_mode).to eq("pin_only")
      end
    end

    it "upgrades an untouched worker_code_and_pin backfill row to pin_only" do
      TenantScope.with_company(company.id) do
        setting = TimekeepingKioskSetting.create!(company: company, identification_mode: "worker_code_and_pin")
        expect(described_class.ensure_demo_pin_only!(company)).to eq(:updated_to_pin_only)
        expect(setting.reload.identification_mode).to eq("pin_only")
      end
    end

    it "preserves an explicit operator-chosen worker_code_and_pin setting" do
      TenantScope.with_company(company.id) do
        setting = TimekeepingKioskSetting.create!(
          company: company,
          identification_mode: "worker_code_and_pin",
          updated_by_user: admin
        )
        expect(described_class.ensure_demo_pin_only!(company)).to eq(:kept_operator_choice)
        expect(setting.reload.identification_mode).to eq("worker_code_and_pin")
      end
    end

    it "is idempotent when already pin_only" do
      TenantScope.with_company(company.id) do
        TimekeepingKioskSetting.create!(company: company, identification_mode: "pin_only")
        expect(described_class.ensure_demo_pin_only!(company)).to eq(:already_pin_only)
      end
    end

    it "refuses non-demo companies" do
      real_company = create(:company, organization: organization, demo: false)
      TenantScope.with_company(real_company.id) do
        expect { described_class.ensure_demo_pin_only!(real_company) }.to raise_error(ArgumentError, /demo company/)
      end
    end

    it "skips when active credentials exceed PIN_ONLY_LIMIT" do
      TenantScope.with_company(company.id) do
        setting = TimekeepingKioskSetting.create!(company: company, identification_mode: "worker_code_and_pin")
        stub_const("#{described_class}::PIN_ONLY_LIMIT", 0)
        employee = create(:employee, company: company, department: nil)
        subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
        TimekeepingKioskWorkerCredential.create!(
          company: company,
          clock_subject: subject,
          employee: employee,
          worker_code: "1001",
          pin_verifier: Timekeeping::KioskPinVerifier.hash_pin("246810"),
          pin_lookup_key_version: 1,
          pin_lookup_digest: "a" * 64,
          status: "active",
          configured_by_user: admin,
          configured_at: Time.current
        )
        expect(described_class.ensure_demo_pin_only!(company)).to eq(:skipped_limit)
        expect(setting.reload.identification_mode).to eq("worker_code_and_pin")
      end
    end

    it "skips when an active credential has no pin_lookup_digest" do
      TenantScope.with_company(company.id) do
        setting = TimekeepingKioskSetting.create!(company: company, identification_mode: "worker_code_and_pin")
        employee = create(:employee, company: company, department: nil)
        subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
        TimekeepingKioskWorkerCredential.create!(
          company: company,
          clock_subject: subject,
          employee: employee,
          worker_code: "1002",
          pin_verifier: Timekeeping::KioskPinVerifier.hash_pin("2468"),
          status: "active",
          configured_by_user: admin,
          configured_at: Time.current
        )
        expect(described_class.ensure_demo_pin_only!(company)).to eq(:skipped_missing_digests)
        expect(setting.reload.identification_mode).to eq("worker_code_and_pin")
      end
    end

    it "skips defensively when a duplicate digest query returns true" do
      TenantScope.with_company(company.id) do
        setting = TimekeepingKioskSetting.create!(company: company, identification_mode: "worker_code_and_pin")
        relation = TimekeepingKioskWorkerCredential.active.where(company_id: company.id)
        allow(TimekeepingKioskWorkerCredential).to receive_message_chain(:active, :where).and_return(relation)
        allow(relation).to receive(:where).with(pin_lookup_digest: nil).and_return(TimekeepingKioskWorkerCredential.none)
        grouped = instance_double(ActiveRecord::Relation)
        having = instance_double(ActiveRecord::Relation, exists?: true)
        allow(relation).to receive(:group).with(:pin_lookup_key_version, :pin_lookup_digest).and_return(grouped)
        allow(grouped).to receive(:having).with("count(*) > 1").and_return(having)

        expect(described_class.ensure_demo_pin_only!(company)).to eq(:skipped_duplicate_digests)
        expect(setting.reload.identification_mode).to eq("worker_code_and_pin")
      end
    end
  end
end
