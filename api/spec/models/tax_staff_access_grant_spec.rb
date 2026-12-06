# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxStaffAccessGrant, type: :model do
  let(:org_a) { create(:organization, name: "Org Alpha") }
  let(:org_b) { create(:organization, name: "Org Beta") }
  let(:company_a) { create(:company, organization: org_a) }
  let(:company_b) { create(:company, organization: org_b) }
  let(:user_a) { create(:user, organization: org_a, company: company_a, role: :tax_only) }
  let(:user_b) { create(:user, organization: org_b, company: company_b, role: :tax_only) }
  let(:admin_a) { create(:user, organization: org_a, company: company_a, role: :org_admin) }

  it "defaults organizations.tax_staff_shared_login_enabled to false" do
    expect(org_a.tax_staff_shared_login_enabled).to be(false)
    expect(org_a.tax_staff_shared_login_enabled?).to be(false)
  end

  it "enforces valid tax_role, status, and revocation timestamp consistency" do
    grant = described_class.new(
      organization: org_a,
      user: user_a,
      tax_role: "invalid_role",
      status: "active",
      granted_by: admin_a,
      granted_at: Time.current
    )
    expect(grant).not_to be_valid
    expect(grant.errors[:tax_role]).to be_present

    grant.tax_role = "admin"
    grant.revoked_at = Time.current
    expect(grant).not_to be_valid
    expect(grant.errors[:revoked_at]).to be_present

    grant.status = "revoked"
    grant.revoked_at = nil
    expect(grant).not_to be_valid
    expect(grant.errors[:revoked_at]).to be_present

    grant.revoked_at = Time.current
    expect(grant).to be_valid
  end

  it "prevents cross-organization grants at both model and DB levels" do
    grant = described_class.new(
      organization: org_a,
      user: user_b,
      tax_role: "employee",
      status: "active",
      granted_by: admin_a,
      granted_at: Time.current
    )
    expect(grant).not_to be_valid
    expect(grant.errors[:user]).to include("must belong to the grant's organization")

    expect do
      ActiveRecord::Base.transaction(requires_new: true) do
        ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            INSERT INTO tax_staff_access_grants
              (organization_id, user_id, tax_role, status, granted_at, metadata, created_at, updated_at)
            VALUES (?, ?, 'employee', 'active', NOW(), '{}'::jsonb, NOW(), NOW())
          SQL
          org_a.id, user_b.id
        ]))
      end
    end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_tax_staff_access_grants_user_organization/)
  end

  it "enforces at most one active grant per (organization_id, user_id) and allows re-grant after revoke" do
    first = described_class.create!(
      organization: org_a,
      user: user_a,
      tax_role: "employee",
      status: "active",
      granted_by: admin_a,
      granted_at: Time.current
    )

    duplicate = described_class.new(
      organization: org_a,
      user: user_a,
      tax_role: "admin",
      status: "active",
      granted_by: admin_a,
      granted_at: Time.current
    )
    expect(duplicate).not_to be_valid
    expect(duplicate.errors[:user]).to include("already has an active Tax staff access grant in this organization")

    expect do
      duplicate.save!(validate: false)
    end.to raise_error(ActiveRecord::RecordNotUnique, /idx_tax_staff_access_grants_one_active_per_user/)

    first.update!(status: "revoked", revoked_by: admin_a, revoked_at: Time.current, revocation_reason: "Role rotated")

    regranted = described_class.create!(
      organization: org_a,
      user: user_a,
      tax_role: "admin",
      status: "active",
      granted_by: admin_a,
      granted_at: Time.current
    )
    expect(regranted).to be_persisted
    expect(regranted).to be_active
  end

  it "enforces at most one active grant per non-nil tax_user_id across organizations and allows reuse after revoke" do
    first = described_class.create!(
      organization: org_a,
      user: user_a,
      tax_role: "admin",
      tax_user_id: 4242,
      status: "active",
      granted_by: admin_a,
      granted_at: Time.current
    )

    collision = described_class.new(
      organization: org_b,
      user: user_b,
      tax_role: "employee",
      tax_user_id: 4242,
      status: "active",
      granted_at: Time.current
    )
    expect(collision).not_to be_valid
    expect(collision.errors[:tax_user_id]).to include("is already bound to another active Tax staff access grant")

    expect do
      collision.save!(validate: false)
    end.to raise_error(ActiveRecord::RecordNotUnique, /idx_tax_staff_access_grants_one_active_per_tax_user/)

    # Multiple active grants with nil tax_user_id remain permitted.
    unlinked = described_class.create!(
      organization: org_b,
      user: user_b,
      tax_role: "employee",
      tax_user_id: nil,
      status: "active",
      granted_at: Time.current
    )
    expect(unlinked).to be_persisted

    # Revoking frees tax_user_id for rebinding.
    first.update!(status: "revoked", revoked_by: admin_a, revoked_at: Time.current, revocation_reason: "Reassigned")
    unlinked.update!(tax_user_id: 4242)
    expect(unlinked.reload.tax_user_id).to eq(4242)
  end
end
