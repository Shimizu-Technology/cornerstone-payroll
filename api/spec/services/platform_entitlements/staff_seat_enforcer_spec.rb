# frozen_string_literal: true

require "rails_helper"

RSpec.describe PlatformEntitlements::StaffSeatEnforcer do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, client_limit: 5) }
  let(:company) { create(:company, organization: organization) }
  let(:super_admin) { create(:user, organization: organization, company: company, role: "super_admin") }
  let(:org_admin) { create(:user, organization: organization, company: company, role: "org_admin") }
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Spec seat limits") }

  def system_tx(&block)
    TenantScope.as_system(reason: "StaffSeatEnforcer spec") do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
        yield
      end
    end
  end

  describe ".consumes_additional_seat?" do
    it "identifies strictly transitions into active billable staff roles" do
      %w[org_admin admin manager accountant tax_only].each do |billable|
        expect(described_class.consumes_additional_seat?(was_active: false, was_role: nil, will_be_active: true, will_be_role: billable)).to be(true)
        expect(described_class.consumes_additional_seat?(was_active: false, was_role: billable, will_be_active: true, will_be_role: billable)).to be(true)
        expect(described_class.consumes_additional_seat?(was_active: true, was_role: "client", will_be_active: true, will_be_role: billable)).to be(true)
        expect(described_class.consumes_additional_seat?(was_active: true, was_role: billable, will_be_active: true, will_be_role: "manager")).to be(false)
        expect(described_class.consumes_additional_seat?(was_active: true, was_role: billable, will_be_active: false, will_be_role: billable)).to be(false)
      end

      %w[super_admin client employee portal_employee].each do |excluded|
        expect(described_class.consumes_additional_seat?(was_active: false, was_role: nil, will_be_active: true, will_be_role: excluded)).to be(false)
        expect(described_class.consumes_additional_seat?(was_active: false, was_role: excluded, will_be_active: true, will_be_role: excluded)).to be(false)
      end
    end
  end

  describe "#check!" do
    it "refuses seat-consuming additions in enforced mode once staff_seat_limit is reached" do
      org_admin
      create(:user, organization: organization, company: company, role: "manager")
      create(:user, organization: organization, company: company, role: "client")
      create(:user, organization: organization, company: company, role: "employee")
      create(:user, organization: organization, company: company, role: "portal_employee")
      super_admin
      create(:user, organization: organization, company: company, role: "accountant", active: false)

      TenantScope.as_system(reason: "Assign seat limit") do
        assigner.assign_organization!(organization: organization, enforcement_mode: "enforced", limits: { staff_seat_limit: 2 })
      end

      expect do
        system_tx do
          described_class.new(organization: organization, actor: org_admin).check!(
            was_active: false, was_role: nil, will_be_active: true, will_be_role: "accountant"
          )
        end
      end.to raise_error(described_class::LimitReached) { |error|
        expect(error.code).to eq("staff_seat_limit_reached")
        expect(error.details).to include(
          current_count: 2,
          staff_seat_limit: 2,
          seasonal_seat_limit: 0,
          seasonal_boost_active: false,
          effective_seat_limit: 2
        )
      }
    end

    it "applies Guam-calendar seasonal boost through seasonal_seats_active_until and blocks after Guam midnight" do
      org_admin
      create(:user, organization: organization, company: company, role: "manager")
      TenantScope.as_system(reason: "Assign seasonal seat limit") do
        assigner.assign_organization!(
          organization: organization,
          enforcement_mode: "enforced",
          limits: { staff_seat_limit: 2, seasonal_seat_limit: 1 },
          seasonal_seats_active_until: Date.new(2026, 12, 6)
        )
      end

      travel_to Time.utc(2026, 12, 6, 13, 59) do # Dec 6 23:59 Guam
        result = system_tx do
          described_class.new(organization: organization, actor: org_admin).check!(
            was_active: false, was_role: nil, will_be_active: true, will_be_role: "accountant"
          )
        end
        expect(result.warnings).to be_empty
      end

      travel_to Time.utc(2026, 12, 6, 14, 0) do # Dec 7 00:00 Guam
        expect do
          system_tx do
            described_class.new(organization: organization, actor: org_admin).check!(
              was_active: false, was_role: nil, will_be_active: true, will_be_role: "accountant"
            )
          end
        end.to raise_error(described_class::LimitReached) { |error|
          expect(error.details).to include(seasonal_boost_active: false, effective_seat_limit: 2)
        }
      end
    end

    it "returns advisory warnings without blocking in advisory mode" do
      org_admin
      TenantScope.as_system(reason: "Assign advisory limit") do
        assigner.assign_organization!(organization: organization, enforcement_mode: "advisory", limits: { staff_seat_limit: 1 })
      end

      result = system_tx do
        described_class.new(organization: organization, actor: org_admin).check!(
          was_active: false, was_role: nil, will_be_active: true, will_be_role: "accountant"
        )
      end

      expect(result.warnings).to contain_exactly(
        include(code: "staff_seat_limit_exceeded", current_count: 1, staff_seat_limit: 1, effective_seat_limit: 1)
      )
    end

    it "allows super_admin override only with a non-blank audit reason and records an audit entry" do
      org_admin
      TenantScope.as_system(reason: "Assign enforced limit") do
        assigner.assign_organization!(organization: organization, enforcement_mode: "enforced", limits: { staff_seat_limit: 1 })
      end

      # Non-super-admin cannot override even with reason.
      expect do
        system_tx do
          described_class.new(organization: organization, actor: org_admin, override_seat_limit: true, override_reason: "Need extra staff").check!(
            was_active: false, was_role: nil, will_be_active: true, will_be_role: "accountant"
          )
        end
      end.to raise_error(described_class::LimitReached)

      # Super admin without reason is refused.
      expect do
        system_tx do
          described_class.new(organization: organization, actor: super_admin, override_seat_limit: true, override_reason: "   ").check!(
            was_active: false, was_role: nil, will_be_active: true, will_be_role: "accountant"
          )
        end
      end.to raise_error(described_class::LimitReached, /audit reason/i)

      # Super admin with valid reason succeeds and records audit.
      target = create(:user, organization: organization, company: company, role: "accountant", active: false)
      system_tx do
        result = described_class.new(
          organization: organization,
          actor: super_admin,
          override_seat_limit: true,
          override_reason: "Approved tax season coverage"
        ).check!(
          was_active: false, was_role: "accountant", will_be_active: true, will_be_role: "accountant"
        )
        expect(result.override_applied).to be(true)
        result.record_override_audit!(target_user: target, action_source: "users#activate")
      end

      audit = TenantScope.as_system(reason: "Read audit") do
        AuditLog.find_by!(action: described_class::OVERRIDE_AUDIT_ACTION, record_id: target.id)
      end
      expect(audit.user_id).to eq(super_admin.id)
      expect(audit.metadata).to include("reason" => "Approved tax season coverage", "action_source" => "users#activate")
    end
  end
end
