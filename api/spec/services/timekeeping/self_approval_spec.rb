# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::SelfApproval do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:approver) { create(:user, role: :manager, organization: organization, company: company) }
  let(:employee) { create(:employee, company: company) }

  def with_company(target = company, &block) = TenantScope.with_company(target.id, &block)

  before do
    with_company { EmployeeAccountLink.create!(user: approver, company: company, employee: employee, status: "active") }
  end

  it "blocks an approver's own shifts with no grant, exactly as before" do
    with_company do
      expect(described_class.permitted?(company: company, actor: approver)).to be(false)
      expect(described_class.blocked_employee_ids(company: company, actor: approver)).to eq(Set[employee.id])
      expect(described_class.blocks?(company: company, actor: approver, employee_id: employee.id)).to be(true)
      expect(described_class.blocks?(company: company, actor: approver, employee_id: nil)).to be(false)
      expect(described_class.blocks?(company: company, actor: admin, employee_id: employee.id)).to be(false)
      expect(Timekeeping::CutoffPendingApprovals.self_employee_ids(company_id: company.id, user_ids: [ approver.id ]))
        .to eq(approver.id => Set[employee.id])
    end
  end

  it "lifts the block only for the named approver in the granting company" do
    with_company { create(:timekeeping_self_approval_grant, company: company, user: approver, granted_by_user: admin) }

    with_company do
      expect(described_class.permitted?(company: company, actor: approver, lock: "FOR SHARE")).to be(true)
      expect(described_class.blocked_employee_ids(company: company, actor: approver)).to be_empty
      expect(described_class.blocks?(company: company, actor: approver, employee_id: employee.id)).to be(false)
      expect(Timekeeping::CutoffPendingApprovals.self_employee_ids(company_id: company.id, user_ids: [ approver.id ])).to eq({})
    end
    with_company(other_company) do
      expect(described_class.permitted?(company: other_company, actor: approver)).to be(false)
    end
  end

  it "labels a reviewer's own decision or correction, and never imported history" do
    record = Struct.new(:company_id, :employee_id, :actor_user_id, :metadata, :review_status).new(company.id, employee.id, approver.id, {}, "approved")
    with_company do
      described_class.mark!(record)
      expect(record.metadata).to eq("self_review" => true)
      expect(described_class.label_for(record)).to eq("Approved own time")

      # A caller-supplied mark is never trusted: imported and someone else's records lose it.
      imported = record.dup.tap { |row| row.metadata = { "external_origin" => {}, "self_review" => true } }
      described_class.mark!(imported)
      expect(imported.metadata).to eq("external_origin" => {})

      someone_else = record.dup.tap { |row| row.metadata = { "self_review" => true }; row.actor_user_id = admin.id }
      described_class.mark!(someone_else)
      expect(someone_else.metadata).to eq({})
      expect(described_class.label_for(someone_else)).to be_nil
    end
    expect(described_class::LABELS.values).to include("Sent back own time", "Fixed own time")
  end

  it "reads symbol keys as strings, so a symbol mark or import flag can't slip past" do
    record = Struct.new(:company_id, :employee_id, :actor_user_id, :metadata, :review_status)
    with_company do
      imported = record.new(company.id, employee.id, approver.id, { external_origin: { "source" => "x" }, self_review: true }, "approved")
      described_class.mark!(imported)
      expect(imported.metadata).to eq("external_origin" => { "source" => "x" })
      expect(described_class.self_review?(imported)).to be(false)

      forged = record.new(company.id, employee.id, admin.id, { self_review: true, note: "x" }, "approved")
      described_class.mark!(forged)
      expect(forged.metadata).to eq("note" => "x")

      own = record.new(company.id, employee.id, approver.id, { note: "x" }, "approved")
      described_class.mark!(own)
      expect(own.metadata).to eq("note" => "x", "self_review" => true)
    end
  end
end
