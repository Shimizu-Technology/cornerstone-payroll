# frozen_string_literal: true

require "rails_helper"

# SPEC.md §8 J3 (docs/certified-payroll/BUILD_PLAN.md CP-1.7 acceptance): the
# certifying official reviews WH-347 #1, completes the second-factor step-up
# and signs; #2 (No Work Performed) and #3 (Final) are built and signed the
# same way. Each signature records the payload and PDF SHA-256 and second
# factor authentication; a non-designated user and a session without a fresh
# second factor are refused; a signed report can't be edited. Synthetic data
# (golden case j3_no_work_and_final).
RSpec.describe "J3: Statement of Compliance signing, No Work and Final (CP-1.7)", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  GOLDEN_J3 = Rails.root.join("spec/fixtures/certified_payroll/golden/j3_no_work_and_final")

  it "signs #1, the No Work #2 and the Final #3 in order, each frozen with its digests" do
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
      input = YAML.safe_load_file(GOLDEN_J3.join("input.yml"))
      expected = YAML.safe_load_file(GOLDEN_J3.join("expected_report.yml")).fetch("reports")
      built = build_certified_golden_case(input)
      admin, employee = built.values_at(:admin, :employee)
      admin.update!(clerk_id: "user_j3_official")
      project = built.fetch(:projects).values.first
      built.fetch(:runs).each do |key, run|
        certified_calculate!(run, employee, **built.fetch(:worksheets).fetch(key))
        certified_commit!(run, admin)
      end
      official = designate_official!(project.company, admin)
      outsider = create(:user, company: project.company, organization: project.company.organization, role: "super_admin",
        clerk_id: "user_j3_outsider")
      auth = ->(user, fva = [ 1, 1 ]) { bearer(user.clerk_id, fva: fva, two_factor_enabled: true).merge("X-Company-Id" => project.company_id.to_s) }
      base = "/api/v1/admin/certified_payroll/reports"

      signatures = expected.map do |want|
        report = CertifiedPayroll::Reports.build!(project: project.reload, week_starting_on: want.fetch("week_starting_on"),
          final_report: want.fetch("final_report"), actor: admin)
        expect([ report.payroll_sequence_number, report.no_work_performed, report.final_report ])
          .to eq(want.values_at("payroll_sequence_number", "no_work_performed", "final_report"))
        report = ready_report!(report, admin)
        params = sign_params(report, admin, official)

        post "#{base}/#{report.id}/sign", params: params, headers: auth.call(outsider), as: :json
        expect(response).to have_http_status(:forbidden)
        post "#{base}/#{report.id}/sign", params: params, headers: auth.call(admin, [ 0, -1 ]), as: :json
        expect(response).to have_http_status(:forbidden)
        post "#{base}/#{report.id}/sign", params: params, headers: auth.call(admin), as: :json
        expect(response).to have_http_status(:ok), -> { response.body }

        signature = report.reload.signature
        expect(report.status).to eq("signed")
        expect(signature).to have_attributes(auth_level: "second_factor", signing_method: "electronic", snapshot_sha256: report.snapshot_sha256)
        expect(signature.payload_sha256).to eq(CertifiedPayrollSignature.digest_for(CertifiedPayrollSignature.canonical_payload(signature.payload)))

        get "#{base}/#{report.id}/pdf", headers: auth.call(admin)
        expect(Digest::SHA256.hexdigest(response.body.b)).to eq(signature.pdf_sha256)

        # A signed report can't be edited.
        report.calculation_snapshot = report.calculation_snapshot.merge("notes" => [ "edited" ])
        expect(report.save).to be(false)
        report.restore_attributes
        expect { ApplicationRecord.transaction(requires_new: true) { report.update_columns(final_report: !report.final_report) } }.to raise_error(ActiveRecord::StatementInvalid, /certified_report_frozen/)
        signature
      end

      expect(signatures.map { |signature| signature.report.reload.payroll_sequence_number }).to eq([ 1, 2, 3 ])
      expect(signatures.map { |signature| signature.report.reload.no_work_performed }).to eq([ false, true, false ])
      expect(signatures.last.report.reload.final_report).to be(true)
      expect(signatures.map(&:pdf_sha256).uniq.size).to eq(3)
    end
  end
end
