# frozen_string_literal: true

require "rails_helper"
require "pdf-reader"

# docs/certified-payroll/BUILD_PLAN.md CP-1.7: signing a weekly report's
# Statement of Compliance, downloading the signed WH-347, the wet-signature
# path and certifying official designation, through the API. Dark like the
# rest of certified payroll. Synthetic data only.
RSpec.describe "Certified payroll Statement of Compliance signatures", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) do
    create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_sign_admin",
      name: "Pat Example")
  end
  let(:other) do
    create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_sign_other",
      name: "Sam Sample")
  end
  let(:worker) { joaquin!(company) }
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:base) { "/api/v1/admin/certified_payroll/reports" }
  let(:officials_path) { "/api/v1/admin/certified_payroll/certifying_officials" }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) { example.run } }

  def headers(user = admin, fva: [ 1, 1 ], **claims)
    bearer(user.clerk_id, fva: fva, two_factor_enabled: true, **claims).merge("X-Company-Id" => company.id.to_s)
  end

  # The downloaded file's name, from Content-Disposition.
  def download_filename
    response.headers["Content-Disposition"][/filename="([^"]+)"/, 1]
  end

  # The report's file name without a status suffix: WH-347_<code>_Payroll_<n>[_RevN]_week_ending_<date>.
  def base_filename(subject)
    CertifiedPayroll::Wh347Pdf.new(report: subject.reload).base_filename
  end

  def ready_j2_report!
    run = weekly_run!(company)
    certified_entries!(run, worker, admin, [
      [ "2026-06-08", "8", project, j2.fetch(:laborer) ], [ "2026-06-09", "8", project, j2.fetch(:laborer) ],
      [ "2026-06-10", "4", project, j2.fetch(:carpenter) ], [ "2026-06-11", "8", project, j2.fetch(:carpenter) ]
    ])
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
    report = CertifiedPayroll::Reports.build!(project: project.reload, week_starting_on: "2026-06-07", final_report: false, actor: admin)
    ready_report!(report, admin)
  end

  it "answers 403 module_off while the switch is off" do
    open_certified_switch!(company, admin)
    report = ready_j2_report!
    official = designate_official!(company, admin)
    close_certified_switch!(company, admin)

    post "#{base}/#{report.id}/sign", params: sign_params(report, admin, official), headers: headers, as: :json
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ])
    get officials_path, headers: headers
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ])
    expect(CertifiedPayrollSignature.count).to eq(0)
  end

  describe "with the switch on" do
    before { open_certified_switch!(company, admin) }

    let!(:report) { ready_j2_report! }
    let!(:official) { designate_official!(company, admin) }

    it "shows the ceremony: the statement text, its digest, the draft's boxes and whether the caller may sign" do
      get "#{base}/#{report.id}/ceremony", headers: headers
      expect(response).to have_http_status(:ok)
      ceremony = response.parsed_body.fetch("ceremony")
      expect(ceremony).to include("version" => CertifiedPayroll::SigningCeremony::VERSION, "digest" => CertifiedPayroll::SigningCeremony::DIGEST,
        "default_boxes" => [ true, true, true, false, true, true ], "box5_required" => true, "copeland_guard" => true)
      expect(ceremony.dig("official", "title")).to eq(official.title)

      get "#{base}/#{report.id}/ceremony", headers: headers(other)
      expect(response.parsed_body.dig("ceremony", "official")).to be_nil
    end

    it "answers 403 to a user who isn't the designated certifying official" do
      post "#{base}/#{report.id}/sign", params: sign_params(report, other, official), headers: headers(other), as: :json
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "not_certifying_official" ])
      expect(report.reload.status).to eq("ready_for_signature")
    end

    it "answers 403 with Clerk's second-factor prompt when the second factor is stale" do
      post "#{base}/#{report.id}/sign", params: sign_params(report, admin, official), headers: headers(fva: [ 1, 30 ]), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification")).to eq("level" => "second_factor",
        "afterMinutes" => MfaPolicy::STEP_UP_MAX_AGE_MINUTES)
      expect(CertifiedPayrollSignature.count).to eq(0)
    end

    it "answers 403 to a session with only a first factor while REQUIRE_MFA is off" do
      expect(MfaPolicy.enabled?).to be(false)
      post "#{base}/#{report.id}/sign", params: sign_params(report, admin, official), headers: headers(fva: [ 0, -1 ]), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")
      expect(CertifiedPayrollSignature.count).to eq(0)
      expect(report.reload.status).to eq("ready_for_signature")
    end

    it "signs, then every download returns the stored signed WH-347 byte for byte" do
      post "#{base}/#{report.id}/sign", params: sign_params(report, admin, official), headers: headers, as: :json
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body.dig("report", "status")).to eq("signed")
      signature = CertifiedPayrollSignature.sole
      expect(response.parsed_body.dig("report", "signature", "id")).to eq(signature.id)

      downloads = Array.new(2) do
        get "#{base}/#{report.id}/pdf", headers: headers(other)
        expect(response).to have_http_status(:ok)
        expect(response.headers["Cache-Control"]).to include("private", "no-store")
        expect(download_filename).to eq("#{base_filename(report)}_SIGNED.pdf")
        response.body.b
      end
      expect(downloads.uniq.size).to eq(1)
      expect(Digest::SHA256.hexdigest(downloads.first)).to eq(signature.pdf_sha256)
      expect(downloads.first).to eq(R2StorageService.new.download(signature.pdf_storage_key).b)

      logs = AuditLog.where(action: "certified_payroll_report#download_pdf")
      expect(logs.count).to eq(2)
      expect(logs.first.metadata).to include("signature_id" => signature.id, "pdf_sha256" => signature.pdf_sha256)
      logged = logs.map(&:metadata).to_json
      [ official.phone, official.email, worker.last_name, worker.ssn_last_four ].each { |value| expect(logged).not_to include(value) }
    end

    it "keeps the signed original downloadable after a revision supersedes the report" do
      get "#{base}/#{report.id}/signed_pdf", headers: headers
      expect(response).to have_http_status(:not_found)

      post "#{base}/#{report.id}/sign", params: sign_params(report, admin, official), headers: headers, as: :json
      expect(response).to have_http_status(:ok), -> { response.body }
      signature = CertifiedPayrollSignature.sole
      post "#{base}/#{report.id}/revise", params: { reason: "Corrected a classification", kind: "non_money", version: report.reload.version }, headers: headers, as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      expect(report.reload.status).to eq("superseded")

      get "#{base}/#{report.id}/pdf", headers: headers
      expect(download_filename).to eq("#{base_filename(report)}_SUPERSEDED.pdf")
      get "#{base}/#{report.id}/signed_pdf", headers: headers(other)
      expect(response).to have_http_status(:ok)
      expect(download_filename).to eq("#{base_filename(report)}_SIGNED.pdf")
      expect(response.headers["Cache-Control"]).to include("private", "no-store")
      expect(Digest::SHA256.hexdigest(response.body.b)).to eq(signature.pdf_sha256)
      expect(response.body.b).to eq(R2StorageService.new.download(signature.pdf_storage_key).b)
    end

    it "keeps an ink-signed original downloadable after a revision supersedes the report" do
      get "#{base}/#{report.id}/wet_signature_pdf", headers: headers
      scan = response.body.b
      post "#{base}/#{report.id}/wet_signature", params: sign_params(report, admin, official).merge(file: uploaded_scan(scan)), headers: headers
      expect(response).to have_http_status(:ok), -> { response.body }
      signature = CertifiedPayrollSignature.sole
      post "#{base}/#{report.id}/revise", params: { reason: "Corrected a classification", kind: "non_money", version: report.reload.version }, headers: headers, as: :json
      expect(response).to have_http_status(:created), -> { response.body }

      get "#{base}/#{report.id}/pdf", headers: headers
      expect(download_filename).to eq("#{base_filename(report)}_SUPERSEDED.pdf")
      get "#{base}/#{report.id}/signed_pdf", headers: headers
      expect(response).to have_http_status(:ok)
      expect(download_filename).to eq("#{base_filename(report)}_WET_SIGNED.pdf")
      expect(response.body.b).to eq(scan)
      expect(Digest::SHA256.hexdigest(response.body.b)).to eq(signature.pdf_sha256)
    end

    it "answers 503, never a draft, when a signed report's stored file can't be read" do
      post "#{base}/#{report.id}/sign", params: sign_params(report, admin, official), headers: headers, as: :json
      expect(response).to have_http_status(:ok), -> { response.body }
      allow_any_instance_of(R2StorageService).to receive(:download_with_limit)
        .and_raise(R2StorageService::DownloadError, "storage unavailable")
      %w[pdf signed_pdf].each do |action|
        get "#{base}/#{report.id}/#{action}", headers: headers
        expect(response).to have_http_status(:service_unavailable)
        expect(response.parsed_body["error"]).to match(/could not be retrieved/)
      end
    end

    it "refuses a signed document whose stored bytes no longer match its digest" do
      post "#{base}/#{report.id}/sign", params: sign_params(report, admin, official), headers: headers, as: :json
      allow_any_instance_of(R2StorageService).to receive(:download_with_limit).and_return("%PDF-tampered")
      get "#{base}/#{report.id}/pdf", headers: headers
      expect(response).to have_http_status(:service_unavailable)
    end

    it "keeps a signed report from changing: reopen, Final box and rebuild are refused" do
      post "#{base}/#{report.id}/sign", params: sign_params(report, admin, official), headers: headers, as: :json
      version = report.reload.version
      post "#{base}/#{report.id}/reopen", params: { version: version }, headers: headers, as: :json
      expect(response).to have_http_status(:conflict)
      patch "#{base}/#{report.id}", params: { version: version, final_report: true }, headers: headers, as: :json
      expect(response).to have_http_status(:conflict)
      post "#{base}/#{report.id}/rebuild", headers: headers, as: :json
      expect(response).to have_http_status(:conflict)
      expect(report.reload.attributes.slice("status", "final_report")).to eq("status" => "signed", "final_report" => false)
    end

    it "refuses an ink-signature upload from someone who isn't the official with 403, before looking at the file" do
      post "#{base}/#{report.id}/wet_signature", params: sign_params(report, other, official), headers: headers(other)
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "not_certifying_official" ])
      post "#{base}/#{report.id}/wet_signature", params: sign_params(report, other, official)
        .merge(file: uploaded_scan("not a scan", filename: "notes.txt", content_type: "text/plain")), headers: headers(other)
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "not_certifying_official" ])
      expect(CertifiedPayrollSignature.count).to eq(0)
    end

    it "prints a DRAFT for an ink signature, then records the uploaded scan as the signed copy" do
      get "#{base}/#{report.id}/wet_signature_pdf", headers: headers(other)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      draft = response.body.b
      expect(PDF::Reader.new(StringIO.new(draft)).pages.first.text).to include("REQUIRES WET SIGNATURE")

      post "#{base}/#{report.id}/wet_signature", params: sign_params(report, other, official).merge(file: uploaded_scan(draft)),
        headers: headers(other)
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "not_certifying_official" ])

      post "#{base}/#{report.id}/wet_signature", params: sign_params(report, admin, official).merge(file: uploaded_scan(draft)),
        headers: headers(fva: [ 0, -1 ])
      expect(response).to have_http_status(:forbidden)

      post "#{base}/#{report.id}/wet_signature", params: sign_params(report, admin, official).merge(file: uploaded_scan(draft)), headers: headers
      expect(response).to have_http_status(:ok), -> { response.body }
      signature = CertifiedPayrollSignature.sole
      expect(signature.signing_method).to eq("wet")

      get "#{base}/#{report.id}/pdf", headers: headers
      expect(response.body.b).to eq(draft)
      expect(download_filename).to eq("#{base_filename(report)}_WET_SIGNED.pdf")
    end
  end

  describe "certifying officials" do
    before { open_certified_switch!(company, admin) }

    let(:clerk) { instance_double(ClerkInvitationService) }

    it "designates the caller, with their own session showing two-step sign-in, and revokes the designation" do
      post officials_path, params: { user_id: admin.id, title: "Payroll Manager", phone: "(671) 555-0100",
        email: "certifying.official@example.test" }, headers: headers, as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      official = CertifiedPayrollCertifyingOfficial.sole
      expect(official).to have_attributes(user_id: admin.id, title: "Payroll Manager", designated_by_user_id: admin.id)

      get officials_path, headers: headers
      expect(response.parsed_body.fetch("officials").map { |row| row.fetch("id") }).to eq([ official.id ])
      expect(response.parsed_body.fetch("candidates").map { |row| row.fetch("id") }).to include(admin.id)

      delete "#{officials_path}/#{official.id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(official.reload.active?).to be(false)
      expect(AuditLog.where(action: %w[certified_payroll_certifying_official#designate certified_payroll_certifying_official#revoke]).count).to eq(2)
      expect(AuditLog.where(action: "certified_payroll_certifying_official#designate").sole.metadata.to_json)
        .not_to include("555-0100", "certifying.official@example.test")
    end

    it "lets payroll staff without setup access see the officials but not name or remove one" do
      official = designate_official!(company, admin)
      accountant = create(:user, company: company, organization: setup.fetch(:organization), role: "accountant",
        clerk_id: "user_sign_accountant", name: "Alex Accountant")
      expect(StaffRolePolicy.allowed?(accountant, :payroll_operations, company: company)).to be(true)
      expect(StaffRolePolicy.allowed?(accountant, :manage_client_configuration, company: company)).to be(false)

      get officials_path, headers: headers(accountant)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("officials").map { |row| row.fetch("id") }).to eq([ official.id ])

      post officials_path, params: { user_id: accountant.id, title: "Accountant", phone: "(671) 555-0102",
        email: "accountant@example.test" }, headers: headers(accountant), as: :json
      expect(response).to have_http_status(:forbidden)
      delete "#{officials_path}/#{official.id}", headers: headers(accountant)
      expect(response).to have_http_status(:forbidden)
      expect(CertifiedPayrollCertifyingOfficial.active.pluck(:id)).to eq([ official.id ])
    end

    it "lists eligible payroll staff even when more than the cap of other logins sort before them" do
      # Staff of another company in the organization: active and in the organization, but they can't run this company's payroll.
      elsewhere = create(:company, organization: setup.fetch(:organization))
      limit = Api::V1::Admin::CertifiedPayroll::CertifyingOfficialsController::CANDIDATE_LIMIT
      outsiders = Array.new(limit + 1) do |index|
        create(:user, company: elsewhere, organization: setup.fetch(:organization), role: "accountant",
          clerk_id: format("user_aaa_elsewhere_%03d", index), name: format("Aaron Elsewhere %03d", index))
      end
      expect(CertifiedPayroll::CertifyingOfficials.eligible?(company, outsiders.first)).to be(false)
      get officials_path, headers: headers
      expect(response).to have_http_status(:ok)
      ids = response.parsed_body.fetch("candidates").map { |row| row.fetch("id") }
      expect(ids).to include(admin.id)
      expect(ids & outsiders.map(&:id)).to be_empty
    end

    it "reads the candidates without writing, with a query count that doesn't grow with the staff list" do
      count_queries = lambda do
        queries = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
          queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i)
        end
        get officials_path, headers: headers
        expect(response).to have_http_status(:ok)
        queries
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end
      add_staff = ->(count, offset) {
        Array.new(count) do |index|
          create(:user, company: company, organization: setup.fetch(:organization), role: "accountant",
            clerk_id: "user_staff_#{offset + index}", name: "Staff Member #{offset + index}")
        end
      }

      add_staff.call(2, 0)
      count_queries.call # warm caches the first request loads once
      few = count_queries.call
      add_staff.call(8, 2)
      many = count_queries.call
      expect(response.parsed_body.fetch("candidates").size).to be >= 10
      expect(many.size).to eq(few.size)
      expect(many.grep(/\A\s*(INSERT|UPDATE|DELETE)/i).reject { |sql| sql.include?("audit_logs") }).to be_empty
    end

    it "refuses a designee without two-step sign-in, checked with Clerk for someone else" do
      allow(ClerkInvitationService).to receive(:new).and_return(clerk)
      allow(clerk).to receive(:lookup_user).with(other.clerk_id).and_return({ user: { "id" => other.clerk_id, "two_factor_enabled" => false } })
      post officials_path, params: { user_id: other.id, title: "Owner", phone: "(671) 555-0101", email: "owner@example.test" },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "user_id")).to include("must have two-step sign-in set up")

      allow(clerk).to receive(:lookup_user).with(other.clerk_id).and_return({ user: { "id" => other.clerk_id, "two_factor_enabled" => true } })
      post officials_path, params: { user_id: other.id, title: "Owner", phone: "(671) 555-0101", email: "owner@example.test" },
        headers: headers, as: :json
      expect(response).to have_http_status(:created)
    end

    it "refuses designating yourself from a session without two-step sign-in, and someone outside the company" do
      post officials_path, params: { user_id: admin.id, title: "Owner", phone: "(671) 555-0101", email: "owner@example.test" },
        headers: bearer(admin.clerk_id, fva: [ 1, -1 ], two_factor_enabled: false).merge("X-Company-Id" => company.id.to_s), as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      outsider = create(:user, role: "super_admin", clerk_id: "user_outsider")
      post officials_path, params: { user_id: outsider.id, title: "Owner", phone: "(671) 555-0101", email: "owner@example.test" },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(CertifiedPayrollCertifyingOfficial.count).to eq(0)
    end
  end
end
