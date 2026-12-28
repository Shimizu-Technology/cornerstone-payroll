# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.7: what the database refuses on
# certified payroll signatures, certifying officials and signed reports,
# whatever the application does.
RSpec.describe "Certified payroll signature guards (CP-1.7)" do
  let(:company) { create(:company, demo: true) }
  let(:actor) { create(:user, company: company) }
  let(:signer) { create(:user, company: company, organization: company.organization) }
  let(:project) { CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor) }
  let(:report) { raw_certified_report!(company: company, project: project, actor: actor) }
  let!(:official) { designate_official!(company, signer, actor: actor) }

  def refused(pattern)
    expect { ApplicationRecord.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def sql(statement)
    ApplicationRecord.connection.execute(statement)
  end

  def make_ready!
    report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
  end

  def signed_report!
    make_ready!
    raw_signature!(report: report, official: official)
    report.update!(status: "signed")
    report
  end

  describe "the report trigger" do
    it "refuses ready_for_signature -> signed without a signature row" do
      make_ready!
      refused(/certified_report_unsigned/) { sql("UPDATE certified_payroll_reports SET status = 'signed' WHERE id = #{report.id}") }
      expect(report.reload.status).to eq("ready_for_signature")
    end

    it "accepts ready_for_signature -> signed with exactly one signature for the report's snapshot" do
      signed_report!
      expect(report.reload.status).to eq("signed")
    end

    it "refuses to reopen a report once it has a signature" do
      make_ready!
      raw_signature!(report: report, official: official)
      refused(/certified_report_signed/) do
        sql("UPDATE certified_payroll_reports SET status = 'draft', ready_at = NULL, ready_by_user_id = NULL WHERE id = #{report.id}")
      end
    end

    it "refuses any content change on a signed report, in raw SQL and through the model" do
      signed_report!
      refused(/certified_report_frozen/) { sql("UPDATE certified_payroll_reports SET snapshot_sha256 = '#{'e' * 64}' WHERE id = #{report.id}") }
      refused(/certified_report_frozen/) { sql("UPDATE certified_payroll_reports SET calculation_snapshot = '{\"rows\": [1]}' WHERE id = #{report.id}") }
      refused(/certified_report_frozen/) { sql("UPDATE certified_payroll_reports SET final_report = true WHERE id = #{report.id}") }
      refused(/certified_report_status/) { sql("UPDATE certified_payroll_reports SET status = 'draft' WHERE id = #{report.id}") }

      model = CertifiedPayrollReport.find(report.id)
      model.snapshot_sha256 = "e" * 64
      expect(model.save).to be(false)
      expect(model.errors[:base]).to include("A signed report can't be changed. Build a revision instead.")
      expect(report.reload.snapshot_sha256).to eq("a" * 64)
    end
  end

  describe "the signature trigger" do
    it "never changes, deletes or truncates a signature" do
      signature = signed_report!.signature
      refused(/certified_signature_immutable/) { sql("UPDATE certified_payroll_signatures SET signer_title = 'Owner' WHERE id = #{signature.id}") }
      refused(/certified_signature_immutable/) { sql("UPDATE certified_payroll_signatures SET pdf_sha256 = '#{'f' * 64}' WHERE id = #{signature.id}") }
      # CP-1.8a: the retention lock decides a delete (held while the project has no completion date).
      refused(/certified_retention_locked/) { sql("DELETE FROM certified_payroll_signatures WHERE id = #{signature.id}") }
      refused(/certified_signature_immutable/) { sql("TRUNCATE certified_payroll_signatures") }
      expect(signature.reload).to be_readonly
      expect { signature.destroy }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect(CertifiedPayrollSignature.where(id: signature.id).count).to eq(1)
    end

    it "refuses a signature for a report that isn't ready for signature" do
      official
      refused(/certified_signature_report/) { raw_signature!(report: report, official: official) }
    end

    it "refuses a signature for a snapshot other than the report's" do
      make_ready!
      refused(/certified_signature_report/) do
        signature = CertifiedPayrollSignature.new(raw_signature_attributes)
        signature.snapshot_sha256 = "b" * 64
        signature.save!(validate: false)
      end
    end

    it "refuses a signer the designation doesn't name, and a revoked designation" do
      make_ready!
      other = create(:user, company: company, organization: company.organization)
      refused(/certified_signature_official|fk_certified_signatures_official/) do
        CertifiedPayrollSignature.new(raw_signature_attributes.merge(signer_user_id: other.id)).save!(validate: false)
      end
      official.update!(revoked_at: Time.current, revoked_by: actor)
      refused(/certified_signature_official/) { CertifiedPayrollSignature.new(raw_signature_attributes).save!(validate: false) }
    end

    it "allows one signature per report" do
      # The report stays ready, so the second insert passes the trigger and only the unique index can refuse it.
      make_ready!
      raw_signature!(report: report, official: official)
      refused(/idx_certified_signatures_report/) do
        CertifiedPayrollSignature.new(raw_signature_attributes(pdf_storage_key: "certified_payroll/spec/second.pdf")).save!(validate: false)
      end
    end
  end

  describe "the certifying official trigger" do
    it "keeps a designation: revoked once, never deleted or edited" do
      refused(/certified_official_fixed/) { sql("UPDATE certified_payroll_certifying_officials SET title = 'Owner' WHERE id = #{official.id}") }
      refused(/certified_official_kept/) { sql("DELETE FROM certified_payroll_certifying_officials WHERE id = #{official.id}") }
      refused(/certified_official_kept|referenced in a foreign key/) { sql("TRUNCATE certified_payroll_certifying_officials") }
      official.update!(revoked_at: Time.current, revoked_by: actor)
      refused(/certified_official_revoked/) do
        sql("UPDATE certified_payroll_certifying_officials SET revoked_at = NULL, revoked_by_user_id = NULL WHERE id = #{official.id}")
      end
    end
  end

  def raw_signature_attributes(**overrides)
    payload = { "report_id" => report.id }
    {
      company_id: company.id, certified_payroll_report_id: report.id, certifying_official_id: official.id, signer_user_id: signer.id,
      signing_method: "electronic", ceremony_version: "v", ceremony_digest: "a" * 64, payload: payload,
      payload_sha256: CertifiedPayrollSignature.digest_for(payload), snapshot_sha256: report.snapshot_sha256, session_ref_sha256: "c" * 64,
      auth_level: "second_factor", second_factor_verified_at: 1.minute.ago, signer_typed_name: signer.name, signer_title: "Payroll Manager",
      signer_phone: "(671) 555-0100", signer_email: "certifying.official@example.test", statement_boxes: [ true, true, true, false, false, true ],
      box5_fringe_benefits: false, box5_confirmed: true, form_version: "wh347_2025_01", form_template_sha256: "b" * 64,
      renderer_version: "spec", pdf_storage_key: "certified_payroll/spec/#{SecureRandom.uuid}.pdf", pdf_sha256: "d" * 64,
      pdf_content_type: "application/pdf", pdf_byte_size: 10, signed_at: Time.current, ip_address: "203.0.113.7"
    }.merge(overrides)
  end
end
