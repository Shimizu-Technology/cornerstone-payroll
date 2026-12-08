# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Platform entitlement records" do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }

  def system(&block)
    TenantScope.as_system(reason: "Platform entitlement model spec", &block)
  end

  def organization_entitlement(**attributes)
    OrganizationEntitlement.new({ organization: organization, effective_on: Date.new(2026, 12, 6), version: 1,
                                  enforcement_mode: "advisory", reason: "Initial plan" }.merge(attributes))
  end

  def company_entitlement(**attributes)
    CompanyEntitlement.new({ company: company, organization: organization, effective_on: Date.new(2026, 12, 6), version: 1,
                             plan_key: "base", enforcement_mode: "advisory", reason: "Initial plan" }.merge(attributes))
  end

  describe OrganizationEntitlement do
    it "validates modes, module keys, limits and the reason" do
      expect(organization_entitlement).to be_valid
      expect(organization_entitlement(enforcement_mode: "strict")).not_to be_valid
      expect(organization_entitlement(enabled_module_keys: %w[company.website])).not_to be_valid
      expect(organization_entitlement(enabled_module_keys: %w[org.firm_ops org.firm_ops])).not_to be_valid
      expect(organization_entitlement(limits: { "client_limit" => 0 })).not_to be_valid
      expect(organization_entitlement(limits: { "client_limit" => 2_147_483_647 })).to be_valid
      expect(organization_entitlement(limits: { "client_limit" => 2_147_483_648 })).not_to be_valid
      expect(organization_entitlement(limits: { "client_limit" => nil, "staff_seat_limit" => nil })).to be_valid
      expect(organization_entitlement(limits: { "staff_seat_limit" => 0 })).not_to be_valid
      expect(organization_entitlement(limits: { "seasonal_seat_limit" => -1 })).not_to be_valid
      expect(organization_entitlement(limits: { "custom_domain_limit" => nil })).to be_valid # defaults below
      expect(organization_entitlement(limits: { "monthly_fee" => 1 })).not_to be_valid
      [ [], "unlimited" ].each do |invalid_limits|
        record = organization_entitlement(limits: invalid_limits)
        expect(record).not_to be_valid
        expect(record.errors[:limits]).to include("must be an object")
      end
      expect(organization_entitlement(reason: "")).not_to be_valid
      expect(organization_entitlement(reason: "x" * 501)).not_to be_valid
      expect(organization_entitlement(ends_on: Date.new(2026, 12, 5))).not_to be_valid
    end

    it "defaults seasonal seats to zero and one custom domain when the website is entitled or implied" do
      record = organization_entitlement(enabled_module_keys: %w[org.firm_ops])
      record.valid?
      expect(record.limits).to eq("seasonal_seat_limit" => 0, "custom_domain_limit" => 1)

      plain = organization_entitlement
      plain.valid?
      expect(plain.limits).to eq("seasonal_seat_limit" => 0)
    end

    it "keeps stored history immutable except for closing fields" do
      record = system { organization_entitlement.tap(&:save!) }
      expect(system { record.update(enforcement_mode: "enforced") }).to be(false)
      expect(record.errors[:base]).to include("Entitlement history can't be changed; write a new version")
      expect(system { record.reload.update(superseded_at: Time.current, ends_on: Date.new(2026, 12, 6)) }).to be(true)

      expect(system { record.reload.update(superseded_at: nil) }).to be(false)
      expect(record.errors[:base]).to include("Superseded entitlement versions cannot be modified")
      expect(system { record.reload.update(ends_on: Date.new(2026, 12, 7)) }).to be(false)
      expect(record.errors[:base]).to include("Superseded entitlement versions cannot be modified")
    end

    it "prevents deleting entitlement versions" do
      record = system { organization_entitlement.tap(&:save!) }
      expect(system { record.destroy }).to be(false)
      expect(record.errors[:base]).to include("Entitlement versions are append-only and cannot be deleted")
      expect { system { record.destroy! } }.to raise_error(ActiveRecord::RecordNotDestroyed)
      expect(system { OrganizationEntitlement.exists?(record.id) }).to be(true)
    end

    it "allows only one current row per organization at the database" do
      system { organization_entitlement.save! }
      expect { system { organization_entitlement(version: 2).save!(validate: false) } }
        .to raise_error(ActiveRecord::RecordNotUnique, /idx_organization_entitlements_one_current/)
    end

    it "rejects invalid rows at the database" do
      system { organization_entitlement.save! }
      expect do
        system do
          ActiveRecord::Base.transaction(requires_new: true) do
            OrganizationEntitlement.where(organization: organization).update_all(enforcement_mode: "strict")
          end
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /organization_entitlements_enforcement_mode_check/)
      expect do
        system do
          ActiveRecord::Base.transaction(requires_new: true) do
            OrganizationEntitlement.where(organization: organization).update_all(ends_on: Date.new(2026, 1, 1))
          end
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /organization_entitlements_ends_on_check/)
    end
  end

  describe CompanyEntitlement do
    it "validates the plan, add-ons, payer and limits" do
      expect(company_entitlement).to be_valid
      expect(company_entitlement.payer_type).to eq("firm")
      expect(company_entitlement(plan_key: "payroll_portals")).not_to be_valid
      expect(company_entitlement(addon_module_keys: %w[org.firm_ops])).not_to be_valid
      expect(company_entitlement(addon_module_keys: %w[company.portals_and_hr])).not_to be_valid
      expect(company_entitlement(payer_type: "agency")).not_to be_valid
      expect(company_entitlement(limits: { "client_limit" => 3 })).not_to be_valid
      expect(company_entitlement(limits: { "custom_domain_limit" => -1 })).not_to be_valid
      [ [], "unlimited" ].each do |invalid_limits|
        record = company_entitlement(limits: invalid_limits)
        expect(record).not_to be_valid
        expect(record.errors[:limits]).to include("must be an object")
      end
      expect(company_entitlement(organization: create(:organization))).not_to be_valid
    end

    it "derives modules from the plan preset plus add-ons" do
      record = company_entitlement(plan_key: "portals_hr", addon_module_keys: %w[company.website])
      record.valid?
      expect(record.module_keys).to eq(%w[core.payroll company.portals_and_hr company.website])
      expect(record.limits).to eq("custom_domain_limit" => 1)
    end

    it "refuses practice copies" do
      practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
      record = company_entitlement(company: practice)
      expect(record).not_to be_valid
      expect(record.errors[:company]).to include(CompanyEntitlement::PRACTICE_COPY_ERROR)
    end

    it "keeps stored history immutable except for closing fields and rejects changes after supersession" do
      record = system { company_entitlement.tap(&:save!) }
      expect(system { record.update(enforcement_mode: "enforced") }).to be(false)
      expect(record.errors[:base]).to include("Entitlement history can't be changed; write a new version")
      expect(system { record.reload.update(superseded_at: Time.current, ends_on: Date.new(2026, 12, 6)) }).to be(true)

      expect(system { record.reload.update(superseded_at: nil) }).to be(false)
      expect(record.errors[:base]).to include("Superseded entitlement versions cannot be modified")
      expect(system { record.reload.update(ends_on: Date.new(2026, 12, 7)) }).to be(false)
      expect(record.errors[:base]).to include("Superseded entitlement versions cannot be modified")
    end

    it "prevents deleting entitlement versions" do
      record = system { company_entitlement.tap(&:save!) }
      expect(system { record.destroy }).to be(false)
      expect(record.errors[:base]).to include("Entitlement versions are append-only and cannot be deleted")
      expect { system { record.destroy! } }.to raise_error(ActiveRecord::RecordNotDestroyed)
      expect(system { CompanyEntitlement.exists?(record.id) }).to be(true)
    end

    it "allows only one current row per company at the database" do
      system { company_entitlement.save! }
      expect { system { company_entitlement(version: 2).save!(validate: false) } }
        .to raise_error(ActiveRecord::RecordNotUnique, /idx_company_entitlements_one_current/)
    end

    it "rejects an unknown plan or payer at the database" do
      system { company_entitlement.save! }
      %w[plan_key payer_type].each do |column|
        expect do
          system do
            ActiveRecord::Base.transaction(requires_new: true) do
              CompanyEntitlement.where(company: company).update_all(column => "other")
            end
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /company_entitlements_#{column}_check/)
      end
    end
  end
end
