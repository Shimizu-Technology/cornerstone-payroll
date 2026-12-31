# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe W4EvidenceCopy do
  include W4ReviewSpecHelpers

  let(:company) do
    create(:company, name: "Harbor Synthetic Co", ein: "12-3456789",
      address_line1: "100 Synthetic Business Road", city: "Hagatna", state: "GU", zip: "96910")
  end
  let(:employee) do
    create(:employee, company: company, first_name: "Taylor", last_name: "Synthetic", hire_date: Date.new(2026, 1, 1),
      ssn_encrypted: "900-42-1111")
  end
  let(:admin) { create(:user, company: company, organization: company.organization, role: :org_admin, clerk_id: "w43_fixture_admin") }
  let(:accountant) { create(:user, company: company, organization: company.organization, role: :accountant) }
  let(:signer) { create(:user, company: company, organization: company.organization, role: :portal_employee) }
  let(:link) { EmployeeAccountLink.create!(company: company, employee: employee, user: signer, status: "active") }
  let(:ceremony) { W4CeremonyVersion.create!(company: company, version: "synthetic-draft", text: "Synthetic ceremony.") }
  let(:submission) do
    W4ReviewSubmission.signed!(employee: employee, actor: signer, link: link) do |locked|
      synthetic_w4_signature!(employee: locked, user: signer, link: link, ceremony: ceremony)
    end
  end

  before do
    stub_w4_fingerprint_key!
    enable_w4_review!(company, admin)
    create(:company_assignment, company: company, user: accountant, granted_by: admin)
  end

  def read_form(bytes)
    PDF::Reader.new(StringIO.new(bytes))
  end

  it "hashes the exact IRS template and prints only a masked identifier on stored copies" do
    edition = W4FormEdition.fetch(2026)
    signature = submission.employee_w4_signature
    pdf = W4OfficialPdf.new(form_year: 2026, entries: signature.payload, signed_on: signature.received_on,
      typed_name: signature.typed_name).generate
    form = read_form(pdf)
    text = form.pages.first.text

    expect(Digest::SHA256.file(edition.template_path).hexdigest).to eq(edition.template_sha256)
    expect(form.page_count).to eq(5)
    expect(form.pages.map { |page| page.attributes[:Annots] }).to all(be_nil)
    expect(text).to include("***-**-1111", "Taylor", "Synthetic", "25.00", "02/01/2026")
    expect(text).not_to include("900-42-1111", "12-3456789")
    expect(signature.payload).not_to have_key("ssn")
  end

  it "prints the NRA notation only when the signer is a nonresident alien" do
    signature = submission.employee_w4_signature
    render = ->(nra) do
      entries = signature.payload.merge("nonresident_alien" => nra, "nra_notation" => true)
      pdf = W4OfficialPdf.new(form_year: 2026, entries: entries, signed_on: signature.received_on,
        typed_name: signature.typed_name).generate
      read_form(pdf).pages.first.text
    end

    expect(render.call(false)).not_to include("Nonresident Alien")
    expect(render.call(true)).to include("Nonresident Alien")
  end

  it "appends only the prior matching SSN on replacement, reproduces it for an admin, and logs no tax ID" do
    request = submission
    expect { employee.update!(ssn_encrypted: "900421111") }.not_to change(EmployeeTaxIdHistory, :count)
    expect { employee.update!(ssn_encrypted: "900-42-2222") }.to change(EmployeeTaxIdHistory, :count).by(1)
    expect { employee.update!(ssn_encrypted: "900-42-3333") }.not_to change(EmployeeTaxIdHistory, :count)
    history = EmployeeTaxIdHistory.find_by!(employee: employee)
    raw = ActiveRecord::Base.connection.select_value("SELECT tin_encrypted FROM employee_tax_id_history WHERE id = #{history.id}")
    expect(raw).not_to include("900421111", "900-42-1111")
    expect(history.as_json).to eq({})

    expect do
      pdf = described_class.new(request: request, actor: admin).agency!
      form = read_form(pdf)
      signature = request.employee_w4_signature
      expect(form.page_count).to eq(6)
      expect(form.pages.second.text).to include(
        "furnished this Form W-4", signature.signed_at.utc.iso8601,
        signature.second_factor_verified_at.utc.iso8601, "second_factor", signature.ceremony_digest, signature.payload_sha256
      )
      text = read_form(pdf).pages.first.text
      expect(text).to include("900-42-1111", "Harbor Synthetic Co", "100 Synthetic Business Road", "12-3456789", "01/01/2026")
      expect(text).not_to include("900-42-2222", "900-42-3333")
    end.to change { AuditLog.where(action: "employee_w4#agency_copy", company_id: company.id).count }.by(1)

    audit = AuditLog.where(company_id: company.id, action: "employee_w4#agency_copy").last
    expect(audit.metadata.keys).to contain_exactly("employee_id", "signature_id", "written_from")
    expect { described_class.new(request: request, actor: accountant).agency! }.to raise_error(W4EvidenceCopy::AccessDenied)
    expect { EmployeeTaxIdHistory.with_audited_agency_ssn(request, actor: accountant) { raise "Unauthorized access" } }
      .to raise_error(W4EvidenceCopy::AccessDenied)
  end

  it "keeps an agency copy masked when the signature cannot be matched" do
    request = submission
    employee.update_columns(ssn_encrypted: "900-42-2222")
    text = read_form(described_class.new(request: request, actor: admin).agency!).pages.first.text

    expect(text).to include("***-**-1111", "original SSN could not be verified")
    expect(text).not_to include("900-42-1111", "900-42-2222")
  end
end
