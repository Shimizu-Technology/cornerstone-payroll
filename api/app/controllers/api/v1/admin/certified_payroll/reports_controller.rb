# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # Weekly certified payroll reports (docs/certified-payroll/BUILD_PLAN.md
        # CP-1.5): the weeks of a project that have or need a report, and the
        # reports themselves with every revision. Dark like the rest of
        # certified payroll: 403 module_off while the switch is off. Writes
        # re-check the switch and entitlement under lock in
        # ::CertifiedPayroll::Reports.
        class ReportsController < BaseController
          include RecentVerification
          PORTAL_EXPORTS_KEY = ::CertifiedPayroll::PortalMappings::KEY

          rescue_from ::CertifiedPayroll::ReportBuilder::NotReady do |error|
            render json: { error: error.message }, status: :conflict
          end
          rescue_from OfficialPdfOverlay::TemplateUnavailableError do |error|
            render json: { error: error.message }, status: :service_unavailable
          end
          rescue_from ::CertifiedPayroll::Wh347Pdf::DoesNotFit do |error|
            render json: { error: error.message }, status: :unprocessable_entity
          end
          rescue_from ::CertifiedPayroll::Wh347Pdf::SnapshotOutdated do |error|
            render json: { error: error.message, code: "snapshot_outdated" }, status: :unprocessable_entity
          end
          rescue_from PdfUnicodeFont::UnprintableName do |error|
            render json: { error: error.message }, status: :unprocessable_entity
          end

          rescue_from ::CertifiedPayroll::PortalMappings::Off do |error|
            render json: { code: "portal_exports_off", error: error.message }, status: :forbidden
          end
          rescue_from ::CertifiedPayroll::PortalFormats::Unavailable, ::CertifiedPayroll::PortalExport::Refused do |error|
            render json: { error: error.message }, status: :unprocessable_entity
          end
          rescue_from ::CertifiedPayroll::PortalExport::Unmapped do |error|
            render json: { code: "unmapped", error: error.message, unmapped: error.details }, status: :unprocessable_entity
          end

          # Declared before SecondFactorRequired (a Refused): Rails uses the last matching handler.
          rescue_from ::CertifiedPayroll::SigningCeremony::Refused do |error|
            render json: { error: error.message, code: error.code }, status: error.status
          end
          rescue_from ::CertifiedPayroll::SigningCeremony::SecondFactorRequired do |error|
            # Always a second factor, whatever REQUIRE_MFA says (never MfaPolicy.step_up_level).
            if impersonated_session?
              render json: { error: "Exit Sign in as before signing.", code: "impersonated" }, status: :forbidden
            elsif error.enrolled?
              render_reverification_required(level: "second_factor")
            else
              render_enrollment_required(message: error.message)
            end
          end
          rescue_from ::CertifiedPayroll::SignedDocumentDownload::IntegrityError do |error|
            render json: { error: error.message }, status: :service_unavailable
          end

          before_action :set_private_no_store_headers, only: %i[pdf export wet_signature_pdf signed_pdf]

          def index
            ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY, required_keys: [ ::CertifiedPayroll::Setup::KEY ],
              optional_keys: [ PORTAL_EXPORTS_KEY ]) do |activations|
              projects = CertifiedPayrollProject.where(company_id: current_company.id).ordered.to_a
              project = if params[:project_id].present?
                projects.find { |row| row.id == params[:project_id].to_i } || raise(ActiveRecord::RecordNotFound)
              else
                projects.find { |row| row.status == "active" } || projects.first
              end
              reports = project ? reports_for(project) : []
              # One batch for every report's correction notice (four queries, not four per report).
              notices = ::CertifiedPayroll::Reports.correction_notices(reports)
              render json: {
                can_manage: can_build?,
                projects: projects.map { |row| { id: row.id, code: row.code, name: row.name, status: row.status,
                                                 requires_no_work_reports: row.requires_no_work_reports } },
                project: project && project_json(project),
                weeks: project ? ::CertifiedPayroll::Reports.weeks(project, notices: notices).reverse.map { |week| week_json(week) } : [],
                reports: reports.map { |report| report_json(report, notices: notices) },
                portal_exports: portal_exports_json(project, activations)
              }
            end
          end

          def show
            ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY, required_keys: [ ::CertifiedPayroll::Setup::KEY ]) do
              report = find_report
              render json: { can_manage: can_build?, report: report_json(report, detail: true) }
            end
          end

          # project_id, week_starting_on (YYYY-MM-DD, the workweek's first day), final_report.
          def create
            project = CertifiedPayrollProject.where(company_id: current_company.id).find(params[:project_id])
            report = ::CertifiedPayroll::Reports.build!(project: project, week_starting_on: params[:week_starting_on],
              final_report: params[:final_report], actor: current_user, revalidate: revalidate)
            render json: { report: report_json(report.reload, detail: true) }, status: :created
          end

          # final_report: the Final box, on a draft. version: the report as the operator saw it (every action below needs it).
          def update
            report = ::CertifiedPayroll::Reports.set_final!(report: find_report, final_report: params[:final_report], actor: current_user,
              expected_version: expected_version!, revalidate: revalidate)
            render json: { report: report_json(report.reload, detail: true) }
          end

          # version: the report as the operator saw it. convert_to (CP-1.8b): switch a revision draft between correction and
          # non_money; it also needs conversion_sha256, the digest the page showed (money and record).
          def rebuild
            report = ::CertifiedPayroll::Reports.rebuild!(report: find_report, actor: current_user, convert_to: params[:convert_to],
              expected_version: params[:version].presence&.to_s, expected_conversion_sha256: params[:conversion_sha256].presence&.to_s,
              revalidate: revalidate)
            render json: { report: report_json(report.reload, detail: true) }
          end

          def ready
            report = ::CertifiedPayroll::Reports.mark_ready!(report: find_report, actor: current_user, expected_version: expected_version!,
              revalidate: revalidate)
            render json: { report: report_json(report.reload, detail: true) }
          end

          def reopen
            report = ::CertifiedPayroll::Reports.reopen!(report: find_report, actor: current_user, expected_version: expected_version!,
              revalidate: revalidate)
            render json: { report: report_json(report.reload, detail: true) }
          end

          # The report drawn on the official Form WH-347 (CP-1.6), from its frozen
          # snapshot. Anyone who can view the report can download it; a superseded
          # revision is marked SUPERSEDED, and until the report is signed (CP-1.7)
          # every other page is marked DRAFT. Each download is
          # audit-logged with digests only: no worker data goes in the log.
          def pdf
            report = ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY,
              required_keys: [ ::CertifiedPayroll::Setup::KEY ]) { find_report }
            return send_signed_document(report) if report.signed? && report.signature
            renderer = ::CertifiedPayroll::Wh347Pdf.new(report: report)
            bytes = renderer.generate
            AuditLog.record!(
              user: current_user, company_id: current_company.id, organization_id: current_company.organization_id,
              action: "#{::CertifiedPayroll::Reports::AUDIT_PREFIX}#download_pdf", record_type: "CertifiedPayrollReport",
              record_id: report.id, subject_name: "#{report.project.code} #{report.label}", event_category: "compliance",
              ip_address: request.remote_ip, user_agent: request.user_agent,
              metadata: { format: renderer.report_format.key, renderer: ::CertifiedPayroll::Wh347Pdf::VERSION, watermark: renderer.watermark,
                          status: report.status, pages: renderer.page_count, snapshot_sha256: report.snapshot_sha256,
                          pdf_sha256: Digest::SHA256.hexdigest(bytes), project_id: report.project_id }
            )
            skip_default_audit_log!
            send_data bytes, filename: renderer.filename, type: "application/pdf", disposition: "attachment"
          end

          # The report as a contractor-portal upload file (CP-2.2), from its frozen
          # snapshot through the project's mapping for portal_type (default
          # custom_csv): one CSV, or a ZIP of parts when the week has more rows
          # than the mapping allows a file. Same access as viewing the report,
          # and dark behind the portal exports switch (403 portal_exports_off).
          # Audit-logged with digests and counts only: no worker data.
          def export
            report, mapping = ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY,
              required_keys: [ ::CertifiedPayroll::Setup::KEY ], optional_keys: [ PORTAL_EXPORTS_KEY ]) do |activations|
              raise ::CertifiedPayroll::PortalMappings::Off, ::CertifiedPayroll::PortalMappings::OFF_MESSAGE unless activations.key?(PORTAL_EXPORTS_KEY)

              found = find_report
              portal_type = params[:portal_type].presence || "custom_csv"
              ::CertifiedPayroll::PortalFormats.current!(portal_type)
              mapping = CertifiedPayrollPortalMapping.where(company_id: current_company.id, project_id: found.project_id, portal_type: portal_type).first
              unless mapping
                raise ::CertifiedPayroll::PortalExport::Refused,
                  "Set up the #{::CertifiedPayroll::PortalFormats::PORTAL_LABELS.fetch(portal_type)} export on the project first."
              end
              [ found, mapping ]
            end
            portal_file = ::CertifiedPayroll::PortalExport.new(report: report, mapping: mapping)
            bytes = portal_file.bytes
            AuditLog.record!(
              user: current_user, company_id: current_company.id, organization_id: current_company.organization_id,
              action: "#{::CertifiedPayroll::Reports::AUDIT_PREFIX}#export_portal", record_type: "CertifiedPayrollReport",
              record_id: report.id, subject_name: "#{report.project.code} #{report.label}", event_category: "compliance",
              ip_address: request.remote_ip, user_agent: request.user_agent, metadata: portal_file.audit_metadata
            )
            skip_default_audit_log!
            send_data bytes, filename: portal_file.filename, type: portal_file.content_type, disposition: "attachment"
          end

          # The Statement of Compliance text, the boxes the draft marks and
          # whether the caller is the company's certifying official: what the
          # signing step shows.
          def ceremony
            ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY, required_keys: [ ::CertifiedPayroll::Setup::KEY ]) do
              report = find_report
              render json: { ceremony: ::CertifiedPayroll::SigningCeremony.ceremony(report, current_user) }
            end
          end

          # Sign electronically (CP-1.7): version, ceremony_version, ceremony_digest, typed_name, title, box5, attested.
          def sign
            signature = ceremony_for(find_report).sign!(sign_params)
            render json: { report: report_json(signature.report.reload, detail: true), signature: signature_json(signature) }
          end

          # The DRAFT WH-347 to sign in ink, for a report ready for signature.
          def wet_signature_pdf
            report = ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY,
              required_keys: [ ::CertifiedPayroll::Setup::KEY ]) { find_report }
            unless report.status == "ready_for_signature"
              return render json: { error: "Only a report marked ready for signature can be printed for an ink signature." }, status: :conflict
            end

            renderer = ::CertifiedPayroll::Wh347Pdf.new(report: report, wet_draft: true)
            bytes = renderer.generate
            audit_download!(report, "download_wet_signature_pdf", format: renderer.report_format.key, watermark: renderer.watermark,
              pages: renderer.page_count, pdf_sha256: Digest::SHA256.hexdigest(bytes))
            send_data bytes, filename: renderer.filename, type: "application/pdf", disposition: "attachment"
          end

          # The signed original as stored at signing (the stamped WH-347 or the ink-signed scan), byte for byte. The
          # pdf download of a superseded revision draws it again marked SUPERSEDED; this keeps the signed evidence
          # reachable after a revision.
          def signed_pdf
            report = ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY,
              required_keys: [ ::CertifiedPayroll::Setup::KEY ]) { find_report }
            return render json: { error: "This report hasn't been signed." }, status: :not_found unless report.signature

            send_signed_document(report)
          end

          # Record an ink signature (CP-1.7): the sign fields plus file, the signed scan.
          def wet_signature
            signature = ceremony_for(find_report).wet_sign!(sign_params, file: params[:file])
            render json: { report: report_json(signature.report.reload, detail: true), signature: signature_json(signature) }
          end

          # CP-1.8b: kind is correction (the pay changed: void and replace, or a supplemental correction) or non_money
          # (labels or the statement; labels holds classifications, wd_modifications and worker_identifiers). Labels are
          # checked strictly by RevisionLabels, so anything that isn't a label is refused rather than dropped.
          def revise
            report = ::CertifiedPayroll::Reports.revise!(report: find_report, reason: params[:reason], kind: params[:kind],
              labels: params[:labels], actor: current_user, expected_version: expected_version!, revalidate: revalidate)
            render json: { report: report_json(report.reload, detail: true) }, status: :created
          end

          private

          # Whether the reports page offers Export, and for which portals this project is set up.
          def portal_exports_json(project, activations)
            return { on: false, mappings: [] } unless activations.key?(PORTAL_EXPORTS_KEY)

            mappings = project ? CertifiedPayrollPortalMapping.where(company_id: current_company.id, project_id: project.id).order(:portal_type) : []
            { on: true, mappings: mappings.map do |mapping|
              { portal_type: mapping.portal_type, label: ::CertifiedPayroll::PortalFormats::PORTAL_LABELS.fetch(mapping.portal_type),
                available: ::CertifiedPayroll::PortalFormats.available?(mapping.portal_type), max_rows_per_file: mapping.max_rows_per_file,
                include_pii: mapping.include_pii }
            end }
          end

          def ceremony_for(report)
            ::CertifiedPayroll::SigningCeremony.new(report: report, actor: current_user, session_claims: @clerk_token_payload,
              ip_address: request.remote_ip, user_agent: request.user_agent, revalidate: revalidate)
          end

          def sign_params
            params.permit(:version, :ceremony_version, :ceremony_digest, :typed_name, :title, :box5, :attested).to_h
          end

          # The stored signed document, byte for byte (its SHA-256 checked against the signature).
          def send_signed_document(report)
            signature = report.signature
            document = ::CertifiedPayroll::SignedDocumentDownload.new(signature: signature).fetch_verified_bytes!
            audit_download!(report, "download_pdf", signature_id: signature.id, signing_method: signature.signing_method,
              format: signature.form_version, status: report.status, pdf_sha256: signature.pdf_sha256)
            send_data document.bytes, filename: document.filename, type: document.content_type, disposition: "attachment"
          end

          def audit_download!(report, action, **metadata)
            AuditLog.record!(
              user: current_user, company_id: current_company.id, organization_id: current_company.organization_id,
              action: "#{::CertifiedPayroll::Reports::AUDIT_PREFIX}##{action}", record_type: "CertifiedPayrollReport",
              record_id: report.id, subject_name: "#{report.project.code} #{report.label}", event_category: "compliance",
              ip_address: request.remote_ip, user_agent: request.user_agent,
              metadata: metadata.merge(snapshot_sha256: report.snapshot_sha256, project_id: report.project_id)
            )
            skip_default_audit_log!
          end

          def signature_json(signature)
            return unless signature

            {
              id: signature.id, signing_method: signature.signing_method, signer_name: signature.signer_typed_name,
              signer_title: signature.signer_title, signed_at: signature.signed_at.iso8601,
              statement_boxes: signature.statement_boxes, box5_fringe_benefits: signature.box5_fringe_benefits,
              form_version: signature.form_version, payload_sha256: signature.payload_sha256, pdf_sha256: signature.pdf_sha256,
              pdf_content_type: signature.pdf_content_type
            }
          end

          def set_private_no_store_headers
            response.headers["Cache-Control"] = "private, no-store"
            response.headers["Pragma"] = "no-cache"
            response.headers["X-Content-Type-Options"] = "nosniff"
          end

          def can_build?
            StaffRolePolicy.allowed?(current_user, :payroll_operations, company: current_company)
          end

          def expected_version!
            params[:version].presence&.to_s || raise(::CertifiedPayroll::Setup::Invalid, "Reload the report and try again.")
          end

          def find_report
            CertifiedPayrollReport.where(company_id: current_company.id).includes(:project, :built_by, :ready_by, :late_after_report, :signature)
              .find(params[:id])
          end

          def reports_for(project)
            CertifiedPayrollReport.where(company_id: current_company.id, project_id: project.id)
              .includes(:project, :built_by, :ready_by, :late_after_report, :signature)
              .order(payroll_sequence_number: :desc, revision_number: :desc).to_a
          end

          def project_json(project)
            {
              id: project.id, code: project.code, name: project.name, status: project.status,
              requires_no_work_reports: project.requires_no_work_reports, next_payroll_sequence_number: project.next_payroll_sequence_number,
              starts_on: project.starts_on&.iso8601
            }
          end

          def week_json(week)
            {
              week_starting_on: week.week_starting_on.iso8601, week_ending_on: week.week_ending_on.iso8601,
              first_day: week.first_day.iso8601, last_day: week.last_day.iso8601, partial: week.partial?,
              held_ranges: week.held_ranges.map { |range| { start: range.first.iso8601, end: range.last.iso8601 } }, state: week.state,
              message: week.message, report_id: week.report&.id, report_label: week.report&.label
            }
          end

          # notices: correction notices already batched for the page (Reports.correction_notices).
          def report_json(report, detail: false, notices: nil)
            snapshot = report.calculation_snapshot
            json = {
              id: report.id, project_id: report.project_id, project_code: report.project.code, label: report.label,
              payroll_sequence_number: report.payroll_sequence_number, revision_number: report.revision_number,
              revision_reason: report.revision_reason, supersedes_report_id: report.supersedes_report_id,
              week_starting_on: report.week_starting_on.iso8601, week_ending_on: report.week_ending_on.iso8601,
              no_work_performed: report.no_work_performed, final_report: report.final_report, status: report.status,
              wd_references: report.wd_references_snapshot, totals: snapshot["totals"], snapshot_sha256: report.snapshot_sha256,
              built_at: report.built_at.iso8601, built_by_name: report.built_by&.name,
              ready_at: report.ready_at&.iso8601, ready_by_name: report.ready_by&.name, version: report.version,
              # A late report (CertifiedPayroll::Reports.weeks): numbered after a later week's report, with the WH-347 note.
              late_after_report_id: report.late_after_report_id, late_note: ::CertifiedPayroll::Reports.late_note_for(report),
              # CP-1.8b: correction or non_money on a revision (nil on revision 0), and the "Revised" note the form carries.
              revision_kind: ::CertifiedPayroll::Reports.revision_kind(report),
              revision_note: (block = ::CertifiedPayroll::Reports.revision_block(report)) &&
                ::CertifiedPayroll::Reports.revision_note(report.payroll_sequence_number, block.fetch("number"), block.fetch("kind")),
              # Why the pay on this live report is no longer what's committed (a void, a reversal, a supplemental correction), or nil.
              correction_notice: notices ? notices[report.id] : ::CertifiedPayroll::Reports.correction_notice(report),
              # The form a PDF download is drawn on (CP-1.6): the signed form's once signed (CP-1.7), a DRAFT before.
              pdf_format: report.signature&.form_version || ::CertifiedPayroll::ReportFormats::CURRENT_WH347,
              signature: signature_json(report.signature),
              # Why the WH-347 can't be downloaded (a snapshot from before its display fields were frozen), or nil.
              pdf_unavailable_reason: ::CertifiedPayroll::Wh347Pdf.unprintable_reason(report),
              # Why the report can't be exported to a portal file (CP-2.2), or nil.
              export_unavailable_reason: ::CertifiedPayroll::PortalExport.unavailable_reason(report)
            }
            return json unless detail

            # The Final box is only for the project's last week: the page shows which report stands in the way.
            later = report.live? ? ::CertifiedPayroll::Reports.later_report(report) : nil
            json.merge(::CertifiedPayroll::Reports.freshness(report)).merge(snapshot: snapshot, later_report_label: later&.label,
              # CP-1.8b: a stale revision draft's digest after a rebuild (money and record), which a kind conversion sends back.
              conversion_sha256: ::CertifiedPayroll::Reports.pending_conversion_sha256(report))
          end
        end
      end
    end
  end
end
