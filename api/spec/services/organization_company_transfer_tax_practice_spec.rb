# frozen_string_literal: true

require "rails_helper"

# p2.08 (#976): a company never moves to another organization while the
# selected invoices or their recipients are tagged tax_practice_origin, or
# while a Tax client links to it (company_has_tax_or_website_links). A
# company with none of them still transfers as before.
RSpec.describe OrganizationCompanyTransfer do
  let(:source) { create(:organization) }
  let!(:primary_company) { create(:company, organization: source, name: "Firm Primary") }
  let!(:company) { create(:company, organization: source, name: "Moving Client") }
  let!(:other_company) { create(:company, organization: source, name: "Staying Client") }
  let!(:profile) { create(:invoice_billing_profile, organization: source, name: "Moving Profile", is_default: false) }
  let!(:recipient) { create(:invoice_recipient, organization: source, company: company) }
  let!(:invoice) do
    create(:invoice, :with_line_item, company: company, organization: source, invoice_billing_profile: profile, invoice_recipient: recipient)
  end
  let(:super_admin) { create(:user, organization: source, company: primary_company, role: :super_admin) }
  let(:tax_blockers) do
    [
      "Selected billing profile has Tax Practice invoices",
      "Selected invoices bill a Tax Practice recipient",
      "Company is linked from Tax Practice clients or a Website site; unlink or tear down first"
    ]
  end

  before { source.update!(primary_company: primary_company) }

  def blockers
    TenantScope.as_system(reason: "Spec transfer preview") do
      described_class.new(company: company.reload, billing_profile: profile).preview.fetch(:blockers)
    end
  end

  def transfer!
    TenantScope.as_system(reason: "Spec transfer") do
      described_class.new(company: company.reload, billing_profile: profile)
        .transfer!(name: "Moving Client LLC", slug: "moving-client-#{SecureRandom.hex(3)}", expected_source_organization_id: source.id,
          actor: super_admin, issuer_legal_name: "Moving Client LLC")
    end
  end

  def link_tax_client!(target_company)
    client = TenantScope.with_tax_staff(source.id) do
      TaxClient.create!(organization: source, client_type: "business", business_name: "Linked Business LLC")
    end
    # The Tax system scope may set the link without a consent (the consent
    # rule binds staff scopes); it is still a business client of the same
    # organization.
    TenantScope.as_tax_system(reason: "Spec Tax client company link", actor: "spec", organization_id: source.id) do
      TaxClient.where(id: client.id).update_all(linked_company_id: target_company.id)
    end
    client
  end

  it "still transfers a company with no Tax Practice invoices, recipients or Tax client links" do
    expect(blockers & tax_blockers).to be_empty
    link_tax_client!(other_company)
    expect(blockers & tax_blockers).to be_empty

    destination = transfer!
    expect(company.reload.organization_id).to eq(destination.id)
    expect(invoice.reload.organization_id).to eq(destination.id)
  end

  it "refuses while a selected invoice is tagged tax_practice_origin" do
    tax_recipient = create(:invoice_recipient, organization: source, company: nil, tax_practice_origin: true)
    create(:invoice, :with_line_item, company: nil, organization: source, invoice_billing_profile: profile,
      invoice_recipient: tax_recipient, tax_practice_origin: true)

    expect(blockers).to include("Selected billing profile has Tax Practice invoices", "Selected invoices bill a Tax Practice recipient")
    expect { transfer! }.to raise_error(described_class::Conflict, /Tax Practice invoices/)
    expect(company.reload.organization_id).to eq(source.id)
  end

  it "refuses when a non-tax selected invoice bills a tagged recipient" do
    tax_recipient = create(:invoice_recipient, organization: source, company: nil, tax_practice_origin: true)
    # The model and require_tax_invoice_for_tax_recipient refuse this pairing;
    # a row from before the guard could still hold it.
    connection = ActiveRecord::Base.connection
    expect { connection.transaction(requires_new: true) { invoice.update_columns(invoice_recipient_id: tax_recipient.id) } }
      .to raise_error(ActiveRecord::StatementInvalid, /tax_practice_recipient_needs_tax_invoice/)
    connection.execute("SET LOCAL session_replication_role = replica")
    invoice.update_columns(invoice_recipient_id: tax_recipient.id)
    connection.execute("SET LOCAL session_replication_role = origin")

    expect(blockers).to include("Selected invoices bill a Tax Practice recipient")
    expect(blockers).not_to include("Selected billing profile has Tax Practice invoices")
    expect { transfer! }.to raise_error(described_class::Conflict, /Tax Practice recipient/)
  end

  it "refuses while a Tax client links to the company, and transfers once it is unlinked" do
    client = link_tax_client!(company)

    expect(blockers).to include("Company is linked from Tax Practice clients or a Website site; unlink or tear down first")
    expect { transfer! }.to raise_error(described_class::Conflict, /linked from Tax Practice clients/)
    expect(company.reload.organization_id).to eq(source.id)

    TenantScope.with_tax_staff(source.id) { TaxClient.where(id: client.id).update_all(linked_company_id: nil) }
    expect(blockers & tax_blockers).to be_empty
    expect(transfer!.id).to eq(company.reload.organization_id)
  end
end
