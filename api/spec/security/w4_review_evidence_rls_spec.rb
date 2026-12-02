# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "W-4 review evidence RLS", :rls do
  include EnforcedRlsHelpers
  include W4ReviewSpecHelpers

  let(:connection) { ActiveRecord::Base.connection }

  def seed(company, suffix)
    TenantScope.with_company(company.id) do
      employee = create(:employee, company: company, hire_date: Date.new(2026, 1, 1), ssn_encrypted: "900-43-1#{suffix}0")
      admin = create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "w43_rls_#{suffix}")
      signer = create(:user, role: :portal_employee, company: company, organization: company.organization)
      ceremony = W4CeremonyVersion.create!(company: company, version: "synthetic", text: "Synthetic ceremony")
      link = EmployeeAccountLink.create!(company: company, employee: employee, user: signer, status: "active")
      enable_w4_review!(company, admin)
      request = W4ReviewSubmission.signed!(employee: employee, actor: signer, link: link) do |locked|
        synthetic_w4_signature!(employee: locked, user: signer, link: link, ceremony: ceremony)
      end
      [ employee, ceremony, request.employee_w4_signature, admin, request ]
    end
  end

  it "limits ceremony and signature access to the current tenant and guards history reads even within it" do
    stub_w4_fingerprint_key!
    a, ceremony_a, signature_a, admin, request_a = seed(create(:company), "01")
    b, ceremony_b, signature_b, = seed(create(:company), "02")
    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
    enforce_as_runtime_role!

    TenantScope.with_company(a.company_id) do
      a.update!(ssn_encrypted: "900-43-1777")
      expect(W4CeremonyVersion.ids).to eq([ ceremony_a.id ])
      expect(EmployeeW4Signature.ids).to eq([ signature_a.id ])
      expect(W4CeremonyVersion.find_by(id: ceremony_b.id)).to be_nil
      expect(EmployeeW4Signature.find_by(id: signature_b.id)).to be_nil
      expect(EmployeeTaxIdHistory.where(employee_id: a.id)).to be_empty

      expect do
        EmployeeTaxIdHistory.transaction(requires_new: true) do
          connection.execute("SET LOCAL app.tax_id_history_access = 'replace'")
          EmployeeTaxIdHistory.insert_all!([ {
            employee_id: b.id, company_id: b.company_id, tin_type: "ssn",
            tin_encrypted: "900-43-1234", tin_fingerprint: "a" * 64,
            tin_fingerprint_key_version: 1, recorded_at: Time.current
          } ], returning: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      pdf = W4EvidenceCopy.new(request: request_a, actor: admin).agency!
      expect(PDF::Reader.new(StringIO.new(pdf)).pages.first.text).to include("900-43-1010")
      expect(EmployeeTaxIdHistory.where(employee_id: a.id)).to be_empty
    end
  end

  it "blocks update, delete and truncate on each evidence table at the database" do
    stub_w4_fingerprint_key!
    employee, ceremony, signature, = seed(create(:company), "01")
    TenantScope.with_company(employee.company_id) do
      employee.update!(ssn_encrypted: "900-43-1777")
      rows = { w4_ceremony_versions: ceremony.id, employee_w4_signatures: signature.id,
               employee_tax_id_history: EmployeeTaxIdHistory.find_by!(employee: employee).id }
      rows.each do |table, id|
        [ "UPDATE #{table} SET id = id WHERE id = #{id}", "DELETE FROM #{table} WHERE id = #{id}", "TRUNCATE #{table} CASCADE" ].each do |sql|
          expect do
            EmployeeW4Signature.transaction(requires_new: true) { connection.execute(sql) }
          end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        end
      end
    end
  end
end
