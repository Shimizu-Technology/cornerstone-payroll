# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationModuleSwitch, type: :model do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:actor) { create(:user, organization: organization, company: company, role: :org_admin) }

  it "defines the exact organization module switch keys, including the Tax Practice and Website switches (#970, #986, #997)" do
    expect(described_class::KEYS).to eq(%w[
      org.firm_ops.enabled org.tax_staff_shared_login
      org.tax_practice.workspace org.tax_practice.client_portal org.tax_practice.public_intake org.tax_practice.native_clock_master
      org.website.publishing
    ])
  end

  it "validates key inclusion, turned_on_at, checks object shape, and close-field consistency" do
    invalid_key = described_class.new(organization: organization, key: "org.unknown", turned_on_at: Time.current)
    expect(invalid_key).not_to be_valid
    expect(invalid_key.errors[:key]).to be_present

    missing_turned_on = described_class.new(organization: organization, key: described_class::FIRM_OPS_KEY, turned_on_at: nil)
    expect(missing_turned_on).not_to be_valid
    expect(missing_turned_on.errors[:turned_on_at]).to be_present

    non_object_checks = described_class.new(organization: organization, key: described_class::FIRM_OPS_KEY,
      turned_on_at: Time.current, checks: [])
    expect(non_object_checks).not_to be_valid
    expect(non_object_checks.errors[:checks]).to be_present

    closed_without_reason = described_class.new(organization: organization, key: described_class::FIRM_OPS_KEY,
      turned_on_at: Time.current, turned_off_at: Time.current, turned_off_by: actor, off_reason: "   ")
    expect(closed_without_reason).not_to be_valid
    expect(closed_without_reason.errors[:off_reason]).to be_present

    open_with_reason = described_class.new(organization: organization, key: described_class::FIRM_OPS_KEY,
      turned_on_at: Time.current, off_reason: "Not closed yet")
    expect(open_with_reason).not_to be_valid
    expect(open_with_reason.errors[:off_reason]).to be_present
  end

  it "enforces at most one open switch per organization and key via partial unique index and allows reopening after close" do
    first_switch = described_class.create!(
      organization: organization,
      key: described_class::FIRM_OPS_KEY,
      turned_on_at: Time.current,
      turned_on_by: actor
    )

    expect do
      described_class.create!(
        organization: organization,
        key: described_class::FIRM_OPS_KEY,
        turned_on_at: Time.current,
        turned_on_by: actor
      )
    end.to raise_error(ActiveRecord::RecordNotUnique, /idx_organization_module_switches_open/)

    # Another key on the same organization can be open simultaneously.
    other_key_switch = described_class.create!(
      organization: organization,
      key: described_class::TAX_STAFF_SHARED_LOGIN_KEY,
      turned_on_at: Time.current,
      turned_on_by: actor
    )
    expect(other_key_switch).to be_open

    # Closing the first switch allows opening a new row for the same key.
    first_switch.update!(turned_off_at: Time.current, turned_off_by: actor, off_reason: "Pause Firm Ops")
    expect(first_switch).not_to be_open

    reopened = described_class.create!(
      organization: organization,
      key: described_class::FIRM_OPS_KEY,
      turned_on_at: Time.current,
      turned_on_by: actor
    )
    expect(reopened).to be_open
    expect(described_class.for_organization(organization).for_key(described_class::FIRM_OPS_KEY).open).to contain_exactly(reopened)
  end

  it "retains append-only history by blocking non-close updates, post-close mutations, and destroy" do
    switch = described_class.create!(
      organization: organization,
      key: described_class::FIRM_OPS_KEY,
      turned_on_at: Time.current,
      turned_on_by: actor
    )

    expect(switch.update(checks: { "mutated" => true })).to be(false)
    expect(switch.errors[:base]).to include(/cannot be modified/i)
    switch.reload

    expect(switch.destroy).to be(false)
    expect(switch.errors[:base]).to include(/must be retained/i)

    expect(switch.update(turned_off_at: Time.current, turned_off_by: actor, off_reason: "Close cleanly")).to be(true)
    expect(switch.update(off_reason: "Rewrite history")).to be(false)
    expect(switch.errors[:base]).to include(/cannot be modified/i)
  end

  it "restricts deleting an organization that has switch history" do
    standalone_org = create(:organization)
    FinanceBook.where(organization_id: standalone_org.id).delete_all
    standalone_org.reload
    described_class.create!(
      organization: standalone_org,
      key: described_class::FIRM_OPS_KEY,
      turned_on_at: Time.current
    )

    expect(standalone_org.destroy).to be(false)
    expect(standalone_org.errors[:base]).to include(/organization module switches/i)
  end
end
