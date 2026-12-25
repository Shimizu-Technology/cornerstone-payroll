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

          before_action :set_private_no_store_headers, only: %i[pdf export]

          def index
            ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY, required_keys: [ ::CertifiedPayroll::Setup::KEY ],
              optional_keys: [ PORTAL_EXPORTS_KEY ]) do |activations|
              projects = CertifiedPayrollProject.where(company_id: current_company.id).ordered.to_a
              project = if params[:project_id].present?
                projects.find { |row| row.id == params[:project_id].to_i } || raise(ActiveRecord::RecordNotFound)
              else
                projects.find { |row| row.status == "active" } || projects.first
              end
              render json: {
                can_manage: can_build?,
                projects: projects.map { |row| { id: row.id, code: row.code, name: row.name, status: row.status,
                                                 requires_no_work_reports: row.requires_no_work_reports } },
                project: project && project_json(project),
                weeks: project ? ::CertifiedPayroll::Reports.weeks(project).reverse.map { |week| week_json(week) } : [],
                reports: project ? reports_for(project).map { |report| report_json(report) } : [],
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

          def rebuild
            report = ::CertifiedPayroll::Reports.rebuild!(report: find_report, actor: current_user, revalidate: revalidate)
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

          def revise
            report = ::CertifiedPayroll::Reports.revise!(report: find_report, reason: params[:reason], actor: current_user,
              expected_version: expected_version!, revalidate: revalidate)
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
            CertifiedPayrollReport.where(company_id: current_company.id).includes(:project, :built_by, :ready_by, :late_after_report).find(params[:id])
          end

          def reports_for(project)
            CertifiedPayrollReport.where(company_id: current_company.id, project_id: project.id).includes(:project, :built_by, :ready_by, :late_after_report)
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

          def report_json(report, detail: false)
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
              late_after_report_id: report.late_after_report_id, late_note: ::CertifiedPayroll::Reports.report_notes(report).first,
              # The form a PDF download is drawn on (CP-1.6); every download is a DRAFT until signing (CP-1.7).
              pdf_format: ::CertifiedPayroll::ReportFormats::CURRENT_WH347,
              # Why the WH-347 can't be downloaded (a snapshot from before its display fields were frozen), or nil.
              pdf_unavailable_reason: ::CertifiedPayroll::Wh347Pdf.unprintable_reason(report),
              # Why the report can't be exported to a portal file (CP-2.2), or nil.
              export_unavailable_reason: ::CertifiedPayroll::PortalExport.unavailable_reason(report)
            }
            return json unless detail

            # The Final box is only for the project's last week: the page shows which report stands in the way.
            later = report.live? ? ::CertifiedPayroll::Reports.later_report(report) : nil
            json.merge(::CertifiedPayroll::Reports.freshness(report)).merge(snapshot: snapshot, later_report_label: later&.label)
          end
        end
      end
    end
  end
end
