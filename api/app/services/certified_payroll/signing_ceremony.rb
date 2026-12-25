# frozen_string_literal: true

require "digest"

module CertifiedPayroll
  # The Statement of Compliance signature on a weekly certified payroll
  # report (docs/certified-payroll/BUILD_PLAN.md CP-1.7, SPEC.md §6 item 2),
  # on the W4EmployeeSigning pattern.
  #
  # Who: only the company's designated certifying official
  # (CertifyingOfficials), still able to run its payroll.
  # How sure: their own second factor verified within
  # MfaPolicy::STEP_UP_MAX_AGE_MINUTES, whatever REQUIRE_MFA says, with no
  # first-factor fallback (the ModuleSwitch::SECOND_FACTOR_KEYS rule), and
  # never from an impersonated session.
  # What: the report as reviewed (its version), only while it is ready for
  # signature and its snapshot still matches the committed payroll; the
  # ceremony text as shown (its digest); boxes 1, 2, 3 and 6, box 4 when an
  # apprentice is on the payroll, and the official's own answer for box 5.
  #
  # electronic (sign!): the WH-347 is drawn with the signer block and a
  # verification footer, stored privately, and the report becomes signed.
  # wet (wet_sign!): the official signs the DRAFT download in ink and uploads
  # the scan, which is stored as the signed document.
  #
  # The document is stored before the transaction (so the company lock isn't
  # held across the upload) and removed again when no signature row names
  # it. Every check is repeated under the lock. The audit entry holds digests
  # and ids only.
  class SigningCeremony
    class Refused < StandardError
      attr_reader :code, :status

      def initialize(message, code:, status: :forbidden)
        super(message)
        @code = code
        @status = status
      end
    end

    class SecondFactorRequired < Refused
      def initialize(enrolled:)
        super(enrolled ? "Confirm it's you with your second sign-in step, then sign again." :
          "Set up two-step sign-in on your own account before signing.",
          code: enrolled ? "second_factor_required" : MfaPolicy::ENROLLMENT_REQUIRED_CODE)
        @enrolled = enrolled
      end

      def enrolled? = @enrolled
    end

    VERSION = "cp-soc-2026-12"
    AUDIT_PREFIX = Reports::AUDIT_PREFIX
    MAX_NAME_LENGTH = 120
    # The Statement of Compliance as Form WH-347 (Rev. January 2025) page 2 prints it.
    BOXES = [
      "The payroll information submitted with this statement is correct and complete for the above project during the above " \
        "period, and the wage and fringe benefit rates paid to the workers, including credit taken for the reasonably " \
        "anticipated costs of a bona fide fringe benefit plan, fund or program, are not less than the applicable wage and " \
        "fringe benefits rates for the classification(s) of work actually performed, as specified in the wage " \
        "determination(s) incorporated into the contract.",
      "All regular payrolls and all other basic records that the contractor is required to maintain for this payroll period " \
        "are complete and accurate and will be made available upon request from the agency or the Department of Labor.",
      "The classifications reported for each laborer or mechanic are the classification(s) of work that each worker actually performed.",
      "Any workers paid as apprentices during the above period are duly registered in a bona fide apprenticeship program " \
        "registered with the Office of Apprenticeship, Employment and Training Administration, United States Department of " \
        "Labor (\"OA\"), or a State Apprenticeship Agency (\"SAA\") recognized by Department of Labor. I have verified the " \
        "registered apprenticeship program information provided below as accurate and applicable to any apprentices " \
        "identified on page 1 of this form.",
      "Fringe benefits have been paid in cash and/or to bona fide fringe benefit plans, funds, or programs. Where the " \
        "contractor is claiming an hourly credit for their contributions to or reasonably anticipated costs of a bona fide " \
        "fringe benefit plan, fund, or program, provide plan information and the hourly credit claimed for each worker " \
        "listed on the previous page of this form.",
      "All workers on the project have been paid the full weekly wages earned, and no rebates or deductions have been or " \
        "will be made either directly or indirectly, other than permissible deductions as defined in 29 CFR part 3."
    ].freeze
    INTRO = "I paid or supervised the payment of the laborers or mechanics working on the above project during the stated " \
      "time period. I certify the following:"
    WARNING = "The willful falsification of any of the above statements may subject the contractor or subcontractor to civil " \
      "or criminal prosecution (see section 1001 of title 18 and section 3729 of title 31 of the United States Code), as " \
      "well as debarment from future federal and federally-assisted contracts."
    ELECTRONIC_NOTICE = "When you select Sign, you are signing this Statement of Compliance. Your electronic signature counts " \
      "the same as signing the form in ink."
    TEXT = ([ INTRO ] + BOXES.each_with_index.map { |box, index| "(#{index + 1}) #{box}" } + [ WARNING, ELECTRONIC_NOTICE ]).join("\n\n").freeze
    DIGEST = Digest::SHA256.hexdigest(TEXT)

    # CP-1.4b (the Copeland Act deduction guard) must be installed before any
    # report is signed (BUILD_PLAN.md CP-1.4b "Must merge before CP-1.7"): the
    # check that every deduction on a covered paycheck is classified and
    # permitted, and the columns it reads.
    def self.copeland_guard_present?
      defined?(CertifiedPayroll::CopelandCheck) == "constant" &&
        CertifiedPayroll::CopelandCheck.respond_to?(:new) &&
        DeductionType.column_names.include?("copeland_category") &&
        EmployeeDeduction.column_names.include?("written_authorization_on_file_on")
    end

    # Boxes 1, 2, 3 and 6 always; 4 when an apprentice is on the payroll;
    # 5 as the official answers it. draft_box5: what the draft shows. When
    # the payroll pays a fringe (cash in lieu or a plan credit), box 5 applies
    # and the official can't clear it.
    def self.default_boxes(report)
      Wh347Pdf.new(report: report).draft_boxes
    end

    def self.ceremony(report, user)
      boxes = default_boxes(report)
      official = CertifyingOfficials.active_for(report.company, user)
      {
        version: VERSION, digest: DIGEST, intro: INTRO, boxes: BOXES, warning: WARNING, notice: ELECTRONIC_NOTICE,
        default_boxes: boxes, box5_required: boxes[4], copeland_guard: copeland_guard_present?,
        official: official && { id: official.id, name: user.name, title: official.title },
        max_name_length: MAX_NAME_LENGTH, step_up_minutes: MfaPolicy::STEP_UP_MAX_AGE_MINUTES
      }
    end

    def initialize(report:, actor:, session_claims:, ip_address:, user_agent:, storage: R2StorageService.new, revalidate: nil)
      @report = report
      @actor = actor
      @claims = session_claims
      @ip_address = ip_address.to_s.first(64).presence || "unknown"
      @user_agent = user_agent.to_s.scrub.truncate(1024)
      @storage = storage
      @revalidate = revalidate
    end

    # params: version, ceremony_digest, typed_name, title, box5 (true/false), attested (true).
    def sign!(params)
      perform!(params, method: "electronic") do |signature_id, now, boxes, official, payload|
        stamp = Wh347Pdf::Stamp.new(name: payload["signer_typed_name"], title: payload["signer_title"], phone: official.phone,
          email: official.email, signed_at: now, reference: signature_id, digest: payload_digest(payload).first(12), boxes: boxes)
        renderer = Wh347Pdf.new(report: report, stamp: stamp)
        bytes = renderer.generate
        { bytes: bytes, content_type: "application/pdf", extension: "pdf", filename: renderer.filename,
          renderer_version: Wh347Pdf::VERSION }
      end
    end

    # params as sign!, plus file: the signed scan (PDF, PNG or JPEG).
    # The scan is read only after the caller is shown to be the official with a fresh second factor.
    def wet_sign!(params, file:)
      perform!(params, method: "wet", scan_file: file) do |_signature_id, _now, _boxes, _official, _payload, scan|
        { bytes: scan.bytes, content_type: scan.content_type, extension: scan.extension, filename: scan.original_filename,
          renderer_version: "wet-scan-v1" }
      end
    end

    private

    attr_reader :report, :actor, :claims, :ip_address, :user_agent, :storage, :revalidate

    def perform!(params, method:, scan_file: nil)
      params = Setup.normalize(params)
      key = nil
      # Checked before anything is drawn or stored; every check runs again under the lock.
      company = report.company
      PlatformEntitlements.require_switch!(company, Setup::KEY)
      raise ModuleSwitch::Off, Setup::OFF_MESSAGE unless ModuleSwitch.on?(company, Setup::KEY)

      now = Time.current
      # Who first: a caller who isn't the official is refused before any second-factor prompt or file read.
      official = verify_official!(company)
      verified_at = verify_factor!(now)
      scan = validate_scan!(scan_file) if method == "wet"
      check_report!(report, params[:version])
      check_ceremony!(params)
      boxes = confirmed_boxes!(report, params)
      typed_name, title = signer_entries!(official, params)
      signature_id = reserve_id
      payload = payload_for(report, official, method, signature_id, now, boxes, typed_name, title, scan)
      document = yield(signature_id, now, boxes, official, payload, scan)
      key = StagingStoragePolicy.new_key(
        "certified_payroll/company_#{company.id}/signed_reports/#{now.utc.strftime('%Y/%m')}/#{SecureRandom.uuid}.#{document.fetch(:extension)}"
      )
      storage.upload_immutable_private(key, document.fetch(:bytes), content_type: document.fetch(:content_type))
      pdf_sha256 = Digest::SHA256.hexdigest(document.fetch(:bytes))

      # Its own savepoint, so a refused insert inside a caller's transaction leaves the connection usable for reconcile_upload!.
      CertifiedPayrollSignature.transaction(requires_new: true) do
        Reports.with_report!(report, revalidate: revalidate) do |locked, switch, project, locked_report|
          official = verify_official!(locked)
          verify_factor!(Time.current)
          # The payload and document name the designation checked before the lock; a replaced one must not sign.
          unless official.id == payload.fetch("certifying_official_id")
            raise Setup::Conflict, "Your certifying official designation changed while you were signing. Open the signing step again."
          end
          check_report!(locked_report, params[:version])
          Reports.check_no_work!(project, locked_report.week_starting_on) if locked_report.no_work_performed
          unless locked_report.snapshot_sha256 == payload.fetch("snapshot_sha256")
            raise Setup::Conflict, "This report changed since you opened it. Review it again."
          end
          fresh = Reports.builder_for(locked_report, project).build!
          unless fresh.snapshot_sha256 == locked_report.snapshot_sha256
            raise Setup::Conflict, "Payroll data for this week changed since the report was marked ready. Reopen it, rebuild it, check it, then sign."
          end
          unless confirmed_boxes!(locked_report, params) == boxes
            raise Setup::Conflict, "This report changed since you opened it. Review it again."
          end

          signature = CertifiedPayrollSignature.new(
            id: signature_id, company: locked, report: locked_report, certifying_official: official, signer: actor,
            signing_method: method, ceremony_version: VERSION, ceremony_digest: DIGEST, payload: payload,
            payload_sha256: payload_digest(payload), snapshot_sha256: locked_report.snapshot_sha256, session_ref_sha256: session_hash,
            auth_level: "second_factor", second_factor_verified_at: verified_at, signer_typed_name: typed_name, signer_title: title,
            signer_phone: official.phone, signer_email: official.email, statement_boxes: boxes, box5_fringe_benefits: boxes[4],
            box5_confirmed: true, form_version: report_format.key, form_template_sha256: report_format.template_sha256,
            renderer_version: document.fetch(:renderer_version), pdf_storage_key: key, pdf_sha256: pdf_sha256,
            pdf_content_type: document.fetch(:content_type), pdf_byte_size: document.fetch(:bytes).bytesize,
            original_filename: method == "wet" ? document.fetch(:filename) : nil, signed_at: now, ip_address: ip_address,
            user_agent: user_agent.presence
          )
          Setup.persist!(signature)
          locked_report.status = "signed"
          Reports.persist!(locked_report)
          Reports.audit!(locked, actor, switch, method == "wet" ? "wet_sign" : "sign", locked_report,
            signature_id: signature.id, signing_method: method, ceremony_version: VERSION, ceremony_digest: DIGEST,
            payload_sha256: signature.payload_sha256, pdf_sha256: pdf_sha256, snapshot_sha256: signature.snapshot_sha256,
            form_version: signature.form_version, box5_fringe_benefits: signature.box5_fringe_benefits,
            certifying_official_id: official.id)
          signature
        end
      end
    rescue StandardError => error
      reconcile_upload!(key) unless key.nil? || error.is_a?(R2StorageService::ObjectAlreadyExistsError)
      raise
    end

    def report_format
      ReportFormats.fetch(ReportFormats::CURRENT_WH347)
    end

    # A Clerk session token's own second factor, fresh; never an impersonation token.
    def verify_factor!(now)
      fresh = claims.is_a?(Hash) && !claims.key?("act") && Current.view_as_grant.nil? &&
        MfaPolicy.recently_verified_second_factor?(claims, now: now)
      raise SecondFactorRequired.new(enrolled: MfaPolicy.second_factor_enrolled?(claims)) unless fresh

      session_hash
      # Clerk floors fva to whole minutes: record the earliest the factor could have been verified.
      now - (MfaPolicy.factor_age_minutes(claims, 1, now: now) + 1).minutes
    end

    def session_hash
      sid = claims["sid"] if claims.is_a?(Hash)
      unless sid.is_a?(String) && sid.match?(/\Asess_[A-Za-z0-9_]{1,128}\z/)
        raise Refused.new("Sign in again before signing.", code: "session_unavailable")
      end

      Digest::SHA256.hexdigest(sid)
    end

    def verify_official!(company)
      official = CertifyingOfficials.active_for(company, actor)
      unless official && CertifyingOfficials.eligible?(company, actor)
        raise Refused.new("Only this company's designated certifying official can sign its certified payrolls.", code: "not_certifying_official")
      end

      official
    end

    def validate_scan!(file)
      WetScanValidator.new(file).validate!
    rescue WetScanValidator::InvalidFile => error
      raise Setup::Invalid.new("The signed scan #{error.message}", details: { file: [ error.message ] })
    end

    def check_report!(subject, version)
      unless SigningCeremony.copeland_guard_present?
        raise Refused.new("Signing is unavailable until the Copeland Act deduction check (CP-1.4b) is installed. Contact Cornerstone.",
          code: "copeland_guard_missing", status: :conflict)
      end
      raise Setup::Conflict, "Only a report marked ready for signature can be signed." unless subject.status == "ready_for_signature"
      raise Setup::Conflict, "This report is already signed." if CertifiedPayrollSignature.exists?(certified_payroll_report_id: subject.id)

      Reports.check_version!(subject, version.presence&.to_s || raise(Setup::Invalid, "Reload the report and try again."))
    end

    def check_ceremony!(params)
      unless params[:ceremony_version].to_s == VERSION && params[:ceremony_digest].is_a?(String) &&
          ActiveSupport::SecurityUtils.secure_compare(params[:ceremony_digest], DIGEST)
        raise Setup::Conflict, "The Statement of Compliance text changed. Open the signing step again to read the current text."
      end
      return if affirmative?(params[:attested])

      raise Setup::Invalid.new("Confirm that you have read the Statement of Compliance and the report.",
        details: { attested: [ "must be confirmed" ] })
    end

    def confirmed_boxes!(subject, params)
      boxes = SigningCeremony.default_boxes(subject)
      box5 = case params[:box5].to_s.downcase
      when "true" then true
      when "false" then false
      else
        raise Setup::Invalid.new("Say whether box 5 (fringe benefits) applies to this payroll.", details: { box5: [ "must be answered" ] })
      end
      if boxes[4] && !box5
        raise Setup::Invalid.new("This payroll pays fringe benefits (cash in lieu or a plan credit), so box 5 applies.",
          details: { box5: [ "applies to this payroll" ] })
      end
      boxes[0, 4] + [ box5, boxes[5] ]
    end

    def signer_entries!(official, params)
      typed_name = params[:typed_name].to_s.squish
      title = params[:title].to_s.squish
      errors = {}
      if typed_name.blank? || typed_name.length > MAX_NAME_LENGTH || !same_words?(typed_name, actor.name)
        errors[:typed_name] = [ "must be your name as it appears on your account (#{actor.name})" ]
      end
      if title.blank? || title.length > MAX_NAME_LENGTH || !same_words?(title, official.title)
        errors[:title] = [ "must be your designated title (#{official.title})" ]
      end
      raise Setup::Invalid.new("Type your name and title exactly as shown.", details: errors) if errors.any?

      [ typed_name, title ]
    end

    def same_words?(typed, expected)
      normalize = ->(value) { value.to_s.unicode_normalize(:nfkc).downcase.gsub(/[^[:alnum:]]+/, " ").squish }
      normalize.call(typed) == normalize.call(expected) && normalize.call(typed).present?
    end

    def affirmative?(value)
      value == true || value.to_s.strip.casecmp?("true")
    end

    def reserve_id
      CertifiedPayrollSignature.connection.select_value(
        "SELECT nextval(pg_get_serial_sequence('certified_payroll_signatures', 'id'))"
      ).to_i
    end

    def payload_for(subject, official, method, signature_id, now, boxes, typed_name, title, scan)
      CertifiedPayrollSignature.canonical_payload({
        "ceremony_version" => VERSION, "ceremony_digest" => DIGEST, "signing_method" => method, "signature_id" => signature_id,
        "company_id" => subject.company_id, "report_id" => subject.id, "project_id" => subject.project_id,
        "payroll_sequence_number" => subject.payroll_sequence_number, "revision_number" => subject.revision_number,
        "week_ending_on" => subject.week_ending_on.iso8601, "final_report" => subject.final_report,
        "no_work_performed" => subject.no_work_performed, "snapshot_sha256" => subject.snapshot_sha256,
        "form_version" => report_format.key, "form_template_sha256" => report_format.template_sha256,
        "statement_boxes" => boxes, "box5_fringe_benefits" => boxes[4], "box5_confirmed" => true,
        "certifying_official_id" => official.id, "signer_user_id" => actor.id, "signer_typed_name" => typed_name,
        "signer_title" => title, "signed_at" => now.utc.iso8601(6), "auth_level" => "second_factor",
        "scan_sha256" => scan&.sha256
      }.compact)
    end

    def payload_digest(payload)
      CertifiedPayrollSignature.digest_for(payload)
    end

    def reconcile_upload!(key)
      return if CertifiedPayrollSignature.unscoped.where(pdf_storage_key: key).exists?

      storage.delete(key)
    rescue StandardError => error
      begin
        PortalUploadCleanup.find_or_create_by!(company_id: report.company_id, file_key: key)
      rescue StandardError => persistence_error
        Rails.logger.error("Certified payroll signed copy cleanup intent unavailable: #{persistence_error.class.name}")
      end
      Rails.logger.error("Certified payroll signed copy cleanup scheduled: #{error.class.name}")
    end
  end
end
