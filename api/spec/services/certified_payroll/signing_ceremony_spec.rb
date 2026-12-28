# frozen_string_literal: true

require "rails_helper"
require "pdf-reader"

# docs/certified-payroll/BUILD_PLAN.md CP-1.7: the Statement of Compliance
# signing ceremony. Synthetic data only.
RSpec.describe CertifiedPayroll::SigningCeremony do
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) do
    create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_ceremony_admin",
      name: "Pat Example")
  end
  let(:worker) { joaquin!(company) }
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:official) { designate_official!(company, admin) }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) { example.run } }

  before { open_certified_switch!(company, admin) }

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

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map { |page| page.runs(merge: true).map(&:text).join("\n") }
  end

  it "signs a ready report: stores the stamped WH-347 whose SHA-256 is recorded, and freezes the report" do
    report = ready_j2_report!
    official
    storage = R2StorageService.new
    signature = ceremony_for(report, admin, storage: storage).sign!(sign_params(report, admin, official))

    expect(report.reload.status).to eq("signed")
    expect(signature).to have_attributes(signing_method: "electronic", auth_level: "second_factor", signer_typed_name: "Pat Example",
      signer_title: official.title, signer_phone: official.phone, form_version: "wh347_2025_01", box5_fringe_benefits: true,
      box5_confirmed: true, snapshot_sha256: report.snapshot_sha256, ceremony_version: described_class::VERSION,
      ceremony_digest: described_class::DIGEST, session_ref_sha256: Digest::SHA256.hexdigest("sess_user_ceremony_admin"),
      ip_address: "203.0.113.7", statement_boxes: [ true, true, true, false, true, true ])
    expect(signature.reload.payload_sha256).to eq(CertifiedPayrollSignature.digest_for(CertifiedPayrollSignature.canonical_payload(signature.payload)))
    expect(signature.payload).to include("report_id" => report.id, "snapshot_sha256" => report.snapshot_sha256, "box5_confirmed" => true)
    expect(signature.second_factor_verified_at).to be <= signature.signed_at

    bytes = storage.download(signature.pdf_storage_key)
    expect(Digest::SHA256.hexdigest(bytes)).to eq(signature.pdf_sha256)
    expect(bytes.bytesize).to eq(signature.pdf_byte_size)
    text = pdf_text(bytes)
    expect(text.join).not_to include("DRAFT")
    expect(text[1]).to include("/s/ Pat Example", "Pat Example, #{official.title}", "07/01/2026", official.email)
    # The phone is written one digit per box on the form's phone line.
    expect(text[1].gsub(/\s+/, "")).to include(official.phone.gsub(/\D/, ""))
    expect(text.first).to include("Signed electronically by Pat Example", "Guam time", "Signature ##{signature.id}",
      "SHA-256 #{signature.short_digest}", "Auth: MFA")

    log = AuditLog.where(action: "certified_payroll_report#sign").sole
    expect(log.metadata).to include("signature_id" => signature.id, "pdf_sha256" => signature.pdf_sha256,
      "payload_sha256" => signature.payload_sha256)
    # A SHA-256 is 64 random hex characters, so the worker's random last four
    # digits can turn up inside one by chance: leave out the known digest
    # fields (each checked to be a digest) and look at everything else.
    digest_fields = %w[pdf_sha256 payload_sha256 snapshot_sha256 ceremony_digest]
    digest_fields.each { |field| expect(log.metadata.fetch(field)).to match(/\A\h{64}\z/) }
    logged = log.metadata.except(*digest_fields).to_json
    [ official.phone, official.email, "Pat Example", worker.last_name, worker.ssn_last_four ].each { |value| expect(logged).not_to include(value) }
  end

  it "prints the same row figures on the signed WH-347 as on the draft" do
    report = ready_j2_report!
    official
    draft = CertifiedPayroll::Wh347Pdf.new(report: report).field_values
    signature = ceremony_for(report, admin).sign!(sign_params(report, admin, official))
    stamp = CertifiedPayroll::Wh347Pdf::Stamp.new(name: "Pat Example", title: official.title, phone: official.phone, email: official.email,
      signed_at: signature.signed_at, reference: signature.id, digest: signature.short_digest, boxes: signature.statement_boxes)
    signed = CertifiedPayroll::Wh347Pdf.new(report: report.reload, stamp: stamp).field_values
    expect(signed.first[:rows]).to eq(draft.first[:rows])
    expect(signed[1].except(:boxes, :certifying_official, :signature, :signed_on, :phone, :email, :footer))
      .to eq(draft[1].except(:boxes, :certifying_official, :signature, :signed_on))
  end

  describe "refusals" do
    let!(:report) { ready_j2_report! }

    def refused_with(error_class, pattern = nil, **options)
      expect { yield }.to raise_error(error_class, pattern)
      expect(report.reload.status).to eq("ready_for_signature")
      expect(CertifiedPayrollSignature.count).to eq(0)
      expect(AuditLog.where(action: "certified_payroll_report#sign").count).to eq(0)
      options
    end

    it "refuses a user who isn't the designated certifying official" do
      official
      other = create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_other")
      refused_with(described_class::Refused, /designated certifying official/) do
        ceremony_for(report, other).sign!(sign_params(report, other, official))
      end
    end

    it "refuses a revoked designation" do
      official.update!(revoked_at: Time.current, revoked_by: admin)
      refused_with(described_class::Refused, /designated certifying official/) do
        ceremony_for(report, admin).sign!(sign_params(report, admin, official))
      end
    end

    it "refuses a second factor older than the step-up window" do
      official
      stale = session_claims(admin, fva: [ 1, MfaPolicy::STEP_UP_MAX_AGE_MINUTES ])
      refused_with(described_class::SecondFactorRequired) do
        ceremony_for(report, admin, claims: stale).sign!(sign_params(report, admin, official))
      end
    end

    it "refuses a session with only a fresh first factor while REQUIRE_MFA is off" do
      official
      expect(MfaPolicy.enabled?).to be(false)
      first_only = session_claims(admin, fva: [ 0, -1 ])
      refused_with(described_class::SecondFactorRequired) do
        ceremony_for(report, admin, claims: first_only).sign!(sign_params(report, admin, official))
      end
    end

    it "refuses an impersonation token" do
      official
      refused_with(described_class::SecondFactorRequired) do
        ceremony_for(report, admin, claims: session_claims(admin, act: { "sub" => "user_support" })).sign!(sign_params(report, admin, official))
      end
    end

    it "refuses signing while the CP-1.4b Copeland check is missing" do
      official
      allow(described_class).to receive(:copeland_guard_present?).and_return(false)
      error = nil
      refused_with(described_class::Refused) do
        ceremony_for(report, admin).sign!(sign_params(report, admin, official))
      rescue described_class::Refused => raised
        error = raised
        raise
      end
      expect([ error.code, error.status ]).to eq([ "copeland_guard_missing", :conflict ])
    end

    it "finds the CP-1.4b Copeland check installed on this build" do
      expect(described_class.copeland_guard_present?).to be(true)
    end

    it "refuses clearing box 5 on a payroll that pays a fringe, and an unanswered box 5" do
      official
      refused_with(CertifiedPayroll::Setup::Invalid, /box 5 applies/) do
        ceremony_for(report, admin).sign!(sign_params(report, admin, official, box5: false))
      end
      refused_with(CertifiedPayroll::Setup::Invalid, /box 5/) do
        ceremony_for(report, admin).sign!(sign_params(report, admin, official, box5: ""))
      end
    end

    it "refuses a typed name or title that isn't the official's, and an unconfirmed statement" do
      official
      refused_with(CertifiedPayroll::Setup::Invalid) { ceremony_for(report, admin).sign!(sign_params(report, admin, official, typed_name: "Someone Else")) }
      refused_with(CertifiedPayroll::Setup::Invalid) { ceremony_for(report, admin).sign!(sign_params(report, admin, official, title: "Owner")) }
      refused_with(CertifiedPayroll::Setup::Invalid, /Confirm/) { ceremony_for(report, admin).sign!(sign_params(report, admin, official, attested: false)) }
    end

    it "refuses a changed ceremony text or report version" do
      official
      refused_with(CertifiedPayroll::Setup::Conflict, /text changed/) do
        ceremony_for(report, admin).sign!(sign_params(report, admin, official, ceremony_digest: "0" * 64))
      end
      refused_with(CertifiedPayroll::Setup::Conflict, /changed since you opened it/) do
        ceremony_for(report, admin).sign!(sign_params(report, admin, official, version: "stale"))
      end
    end

    it "refuses a draft" do
      official
      CertifiedPayroll::Reports.reopen!(report: report, actor: admin, expected_version: report.version)
      expect { ceremony_for(report.reload, admin).sign!(sign_params(report, admin, official)) }
        .to raise_error(CertifiedPayroll::Setup::Conflict, /ready for signature/)
      expect(CertifiedPayrollSignature.count).to eq(0)
    end

    it "removes the stored copy when the signature can't be saved" do
      official
      storage = R2StorageService.new
      allow(CertifiedPayroll::Reports).to receive(:audit!).and_raise(ActiveRecord::StatementInvalid, "boom")
      keys = []
      allow(storage).to receive(:upload_immutable_private).and_wrap_original do |original, key, *args, **kwargs|
        keys << key
        original.call(key, *args, **kwargs)
      end
      expect { ceremony_for(report, admin, storage: storage).sign!(sign_params(report, admin, official)) }.to raise_error(ActiveRecord::StatementInvalid)
      expect(keys.size).to eq(1)
      expect(storage.exists?(keys.first)).to be(false)
      expect(report.reload.status).to eq("ready_for_signature")
    end
  end

  describe "review round 1" do
    let!(:report) { ready_j2_report! }

    it "refuses when the official's designation was replaced between the checks and the lock" do
      official
      replaced_at = 1.minute.ago
      official.update!(revoked_at: replaced_at, revoked_by: admin)
      replacement = designate_official!(company, admin)
      # The first check sees the old designation (as it was before the swap); the check under the lock sees the new one.
      allow(CertifiedPayroll::CertifyingOfficials).to receive(:active_for).and_return(official, replacement)
      allow(CertifiedPayroll::CertifyingOfficials).to receive(:eligible?).and_return(true)
      expect { ceremony_for(report, admin).sign!(sign_params(report, admin, replacement)) }
        .to raise_error(CertifiedPayroll::Setup::Conflict, /designation changed/)
      expect(CertifiedPayrollSignature.count).to eq(0)
      expect(report.reload.status).to eq("ready_for_signature")
    end

    it "signs with a #{described_class::MAX_NAME_LENGTH}-character title, the longest a designation allows" do
      expect(described_class::MAX_NAME_LENGTH).to eq(CertifiedPayrollCertifyingOfficial.validators_on(:title)
        .grep(ActiveModel::Validations::LengthValidator).sole.options.fetch(:maximum))
      long = designate_official!(company, admin, title: ("Senior Payroll Compliance Officer " * 10).strip.first(described_class::MAX_NAME_LENGTH))
      signature = ceremony_for(report, admin).sign!(sign_params(report, admin, long))
      expect(signature.signer_title.length).to eq(described_class::MAX_NAME_LENGTH)
    end

    it "refuses someone who isn't the official before asking for a second factor or reading the scan" do
      official
      other = create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_not_official")
      expect(CertifiedPayroll::WetScanValidator).not_to receive(:new)
      stale = session_claims(other, fva: [ 0, -1 ])
      expect { ceremony_for(report, other, claims: stale).sign!(sign_params(report, other, official)) }
        .to raise_error(described_class::Refused, /designated certifying official/)
      expect { ceremony_for(report, other).wet_sign!(sign_params(report, other, official), file: nil) }
        .to raise_error(described_class::Refused, /designated certifying official/)
      expect { ceremony_for(report, admin, claims: session_claims(admin, fva: [ 0, -1 ])).wet_sign!(sign_params(report, admin, official), file: nil) }
        .to raise_error(described_class::SecondFactorRequired)
    end

    it "refuses signing a No Work report while a payroll that overlaps its week is open" do
      official
      project.update!(requires_no_work_reports: true)
      no_work = CertifiedPayroll::Reports.build!(project: project.reload, week_starting_on: "2026-06-14", final_report: false, actor: admin)
      expect(no_work.no_work_performed).to be(true)
      no_work = ready_report!(no_work, admin)
      weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      expect { ceremony_for(no_work, admin).sign!(sign_params(no_work, admin, official)) }
        .to raise_error(CertifiedPayroll::Setup::Conflict, /isn't committed yet, so it can't be reported as No Work/)
      expect(no_work.reload.status).to eq("ready_for_signature")
    end

    it "keeps the connection usable to clean up the stored copy when the insert fails inside a caller's transaction" do
      official
      storage = R2StorageService.new
      keys = []
      allow(storage).to receive(:upload_immutable_private).and_wrap_original do |original, key, *args, **kwargs|
        keys << key
        original.call(key, *args, **kwargs)
      end
      # A real database error, which aborts the surrounding transaction unless the signing runs in its own savepoint.
      allow(CertifiedPayroll::Reports).to receive(:audit!) { CertifiedPayrollSignature.connection.execute("SELECT 1 / 0") }
      CertifiedPayrollSignature.transaction do
        expect { ceremony_for(report, admin, storage: storage).sign!(sign_params(report, admin, official)) }
          .to raise_error(ActiveRecord::StatementInvalid, /division by zero/)
        expect(CertifiedPayrollSignature.connection.select_value("SELECT 1")).to eq(1)
      end
      expect(keys.size).to eq(1)
      expect(storage.exists?(keys.first)).to be(false)
      expect(PortalUploadCleanup.where(file_key: keys.first)).to be_empty
    end

    it "keeps the signed document when a cleanup request names it after the signature committed" do
      official
      storage = R2StorageService.new
      allow(R2StorageService).to receive(:new).and_return(storage)
      signature = ceremony_for(report, admin, storage: storage).sign!(sign_params(report, admin, official))
      cleanup = PortalUploadCleanup.create!(company_id: company.id, file_key: signature.pdf_storage_key)

      PortalUploadCleanupJob.perform_now(cleanup.id)

      expect(cleanup.reload.completed_at).to be_present
      expect(storage.download(signature.pdf_storage_key).bytesize).to eq(signature.pdf_byte_size)
    end

    it "checks eligibility without deactivating a closed practice login" do
      practice = create(:user, company: company, organization: setup.fetch(:organization), role: "accountant", clerk_id: "user_practice_login")
      allow(practice).to receive_messages(practice_company_id?: true, practice_portal_open?: false)
      expect(TestWorkspace::PortalAccess).not_to receive(:deactivate_if_closed!)
      expect(CertifiedPayroll::CertifyingOfficials.eligible?(company, practice)).to be(false)
      # A role without payroll_operations is refused before any account check runs.
      outsider = create(:user, company: company, organization: setup.fetch(:organization), role: "accountant", clerk_id: "user_tax_only_like")
      allow(StaffRolePolicy).to receive(:allowed?).and_call_original
      allow(StaffRolePolicy).to receive(:allowed?).with(outsider, :payroll_operations, company: company).and_return(false)
      expect(outsider).not_to receive(:payroll_access_allowed?)
      expect(CertifiedPayroll::CertifyingOfficials.eligible?(company, outsider)).to be(false)
    end

    it "keeps a designation's phone and email out of logs and inspect output" do
      expect(CertifiedPayrollCertifyingOfficial.filter_attributes).to include(:phone, :email)
      expect(official.inspect).not_to include(official.phone, official.email)
    end

    it "keeps the second factor inside the step-up window before signing, in the model and the database" do
      official
      late = signature_row_attributes(report, official, second_factor_verified_at: (MfaPolicy::STEP_UP_MAX_AGE_MINUTES + 1).minutes.ago)
      record = CertifiedPayrollSignature.new(late)
      expect(record).not_to be_valid
      expect(record.errors[:second_factor_verified_at]).to include("must be within #{MfaPolicy::STEP_UP_MAX_AGE_MINUTES} minutes before signing")
      expect do
        CertifiedPayrollSignature.transaction(requires_new: true) { record.save!(validate: false) }
      end.to raise_error(ActiveRecord::StatementInvalid, /certified_signatures_factor_order_check/)
      expect(CertifiedPayrollSignature.new(signature_row_attributes(report, official, second_factor_verified_at: 2.minutes.ago))).to be_valid
    end
  end

  describe "the wet-signature path" do
    let!(:report) { ready_j2_report! }

    it "records the uploaded scan as the signed document" do
      official
      draft = CertifiedPayroll::Wh347Pdf.new(report: report, wet_draft: true)
      bytes = draft.generate
      expect(draft.filename).to end_with("_DRAFT_FOR_WET_SIGNATURE.pdf")
      expect(pdf_text(bytes).join).to include("REQUIRES WET SIGNATURE")

      storage = R2StorageService.new
      signature = ceremony_for(report, admin, storage: storage).wet_sign!(sign_params(report, admin, official),
        file: uploaded_scan(bytes, filename: "signed-wh347.pdf"))
      expect(signature).to have_attributes(signing_method: "wet", pdf_content_type: "application/pdf", pdf_sha256: Digest::SHA256.hexdigest(bytes),
        original_filename: "signed-wh347.pdf", auth_level: "second_factor")
      expect(signature.payload).to include("scan_sha256" => Digest::SHA256.hexdigest(bytes), "signing_method" => "wet")
      expect(storage.download(signature.pdf_storage_key)).to eq(bytes)
      expect(report.reload.status).to eq("signed")
      expect(AuditLog.where(action: "certified_payroll_report#wet_sign").count).to eq(1)
    end

    it "names a stored scan from the report, without its current status, also after a revision" do
      official
      png = "\x89PNG\r\n\x1A\n".b + ("\x00".b * 64)
      signature = ceremony_for(report, admin).wet_sign!(sign_params(report, admin, official),
        file: uploaded_scan(png, filename: "scan.png", content_type: "image/png"))
      base = CertifiedPayroll::Wh347Pdf.new(report: report.reload).base_filename
      expect(base).not_to match(/SIGNED|SUPERSEDED|DRAFT|\.pdf/)
      expect(CertifiedPayroll::SignedDocumentDownload.new(signature: signature).fetch_verified_bytes!.filename).to eq("#{base}_WET_SIGNED.png")

      CertifiedPayroll::Reports.revise!(report: report, reason: "Corrected a classification", kind: "non_money", actor: admin)
      expect(report.reload.status).to eq("superseded")
      download = CertifiedPayroll::SignedDocumentDownload.new(signature: signature.reload).fetch_verified_bytes!
      expect(download.filename).to eq("#{base}_WET_SIGNED.png")
      expect(download.bytes).to eq(png)
    end

    it "accepts a PNG photo and refuses other files, an oversized scan and a mislabelled one" do
      official
      png = "\x89PNG\r\n\x1A\n".b + ("\x00".b * 64)
      expect { ceremony_for(report, admin).wet_sign!(sign_params(report, admin, official), file: uploaded_scan("hello", filename: "scan.txt", content_type: "text/plain")) }
        .to raise_error(CertifiedPayroll::Setup::Invalid, /PDF, PNG or JPEG/)
      expect { ceremony_for(report, admin).wet_sign!(sign_params(report, admin, official), file: uploaded_scan("%PDF-1.4 fake", filename: "scan.png", content_type: "image/png")) }
        .to raise_error(CertifiedPayroll::Setup::Invalid, /file type/)
      stub_const("CertifiedPayroll::WetScanValidator::MAX_FILE_SIZE", 10)
      expect { ceremony_for(report, admin).wet_sign!(sign_params(report, admin, official), file: uploaded_scan(png, filename: "scan.png", content_type: "image/png")) }
        .to raise_error(CertifiedPayroll::Setup::Invalid, /10 MB/)
      expect(CertifiedPayrollSignature.count).to eq(0)
    end

    it "applies the same official and second-factor rule to the upload" do
      official
      other = create(:user, company: company, organization: setup.fetch(:organization), role: "super_admin", clerk_id: "user_other_wet")
      bytes = CertifiedPayroll::Wh347Pdf.new(report: report, wet_draft: true).generate
      expect { ceremony_for(report, other).wet_sign!(sign_params(report, other, official), file: uploaded_scan(bytes)) }
        .to raise_error(described_class::Refused, /designated/)
      expect { ceremony_for(report, admin, claims: session_claims(admin, fva: [ 0, -1 ])).wet_sign!(sign_params(report, admin, official), file: uploaded_scan(bytes)) }
        .to raise_error(described_class::SecondFactorRequired)
      expect(CertifiedPayrollSignature.count).to eq(0)
    end
  end
end
