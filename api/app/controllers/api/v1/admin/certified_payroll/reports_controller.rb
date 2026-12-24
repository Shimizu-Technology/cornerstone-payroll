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
          rescue_from ::CertifiedPayroll::ReportBuilder::NotReady do |error|
            render json: { error: error.message }, status: :conflict
          end

          def index
            ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY, required_keys: [ ::CertifiedPayroll::Setup::KEY ]) do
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
                reports: project ? reports_for(project).map { |report| report_json(report) } : []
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

          def revise
            report = ::CertifiedPayroll::Reports.revise!(report: find_report, reason: params[:reason], actor: current_user,
              expected_version: expected_version!, revalidate: revalidate)
            render json: { report: report_json(report.reload, detail: true) }, status: :created
          end

          private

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
              late_after_report_id: report.late_after_report_id, late_note: ::CertifiedPayroll::Reports.report_notes(report).first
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
