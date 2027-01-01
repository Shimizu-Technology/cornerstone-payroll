# frozen_string_literal: true

require "rails_helper"

# ShiftReview.user_ids_able_to_review answers for many people at once. It must
# always give can_review_company?'s answer, which every action still asks.
RSpec.describe Timekeeping::ShiftReview, ".user_ids_able_to_review" do
  # Every address is listed for a demo until an example says otherwise.
  before { allow(DemoOutbound).to receive(:allowed?) { |email| @listed.nil? || @listed.include?(email) } }

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:elsewhere) { create(:company, organization: create(:organization)) }

  def person(role, home: company, **attributes)
    create(:user, role: role, organization: home.organization, company: home, **attributes)
  end

  def grant(user, client_management: false, **attributes)
    user.company_assignments.where(company: company).delete_all
    CompanyAssignment.new(user: user, company: company, client_management: client_management,
      granted_by: client_management ? owner : nil, **attributes).save!(validate: false)
    user
  end

  let(:owner) { create(:user, role: :org_admin, organization: organization, company: company) }
  let!(:people) do
    other_client = create(:company, organization: organization)
    {
      super_admin: person(:super_admin, home: elsewhere), org_admin: person(:org_admin), admin: person(:admin),
      admin_turned_off: person(:admin, active: false), admin_of_another_firm: person(:org_admin, home: elsewhere),
      manager: grant(person(:manager)), manager_expired: grant(person(:manager), expires_at: 1.day.ago),
      manager_revoked: person(:manager).tap { |user| user.company_assignments.delete_all },
      manager_of_another_client: person(:manager, home: other_client),
      accountant: grant(person(:accountant)), accountant_client_management: grant(person(:accountant), client_management: true),
      accountant_expired: grant(person(:accountant), client_management: true, expires_at: 1.day.ago),
      supervisor: grant(person(:time_supervisor)), supervisor_expired: grant(person(:time_supervisor), expires_at: 1.minute.ago),
      supervisor_unassigned: person(:time_supervisor).tap { |user| user.company_assignments.delete_all },
      client: grant(person(:client)), worker: person(:portal_employee)
    }
  end

  def bulk_names = described_class.user_ids_able_to_review(company: company, user_ids: people.values.map(&:id)).then { |ids| people.select { |_name, user| ids.include?(user.id) }.keys }
  def one_by_one = people.select { |_name, user| described_class.can_review_company?(user: User.find(user.id), company: Company.find(company.id)) }.keys

  it "names exactly the people can_review_company? lets in" do
    expect(bulk_names).to match_array(one_by_one)
    expect(bulk_names).to contain_exactly(:super_admin, :org_admin, :admin, :manager, :accountant_client_management, :supervisor)
  end

  it "agrees when the client or the firm is turned off, and in a support session" do
    company.update_columns(active: false)
    expect(bulk_names).to eq(one_by_one).and eq([])

    company.update_columns(active: true)
    organization.update_columns(status: "suspended")
    company.reload
    expect(bulk_names).to eq(one_by_one).and eq([ :super_admin ])

    organization.update_columns(status: "active")
    company.reload
    allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant))
    expect(bulk_names).to eq(one_by_one).and eq([])
  end

  context "with a demo company, where a supervisor's address must be listed" do
    let(:company) do
      create(:company, organization: organization, payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "bulk-reviewers" })
    end

    it "agrees, listed or not" do
      @listed = []
      expect(bulk_names).to match_array(one_by_one)
      expect(bulk_names).to include(:manager).and(satisfy { |names| names.exclude?(:supervisor) })

      @listed = [ people[:supervisor].email ]
      expect(bulk_names).to match_array(one_by_one)
      expect(bulk_names).to include(:supervisor)
    end
  end
end
