# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::KioskSettings, type: :service do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, demo: true) }
  let(:admin) { create(:user, :super_admin, organization: organization, company: company) }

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
  end
end
