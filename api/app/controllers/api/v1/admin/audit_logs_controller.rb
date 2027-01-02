# frozen_string_literal: true

require "csv"

module Api
  module V1
    module Admin
      class AuditLogsController < BaseController
        DEFAULT_PER_PAGE = 50
        MAX_PER_PAGE = 100
        LEGACY_DOCUMENT_ACCESS_PATTERN = "(download|export|pdf|csv|xlsx|ascii|print|preview)"
        DOCUMENT_ACCESS_SQL = <<~SQL.squish.freeze
          event_category = :document_category
          OR (
            event_category = :legacy_category
            AND (jsonb_exists(metadata, 'access_type') OR regexp_replace(action, '^.*#', '') ~* :legacy_action_pattern)
          )
        SQL

        WORKER_LIST_LIMIT = 5_000

        before_action :authorize_security_history_access!
        before_action :resolve_access_scope!
        before_action :resolve_worker_filter!, only: %i[index export]

        def index
          scope = filtered_scope
          total = scope.count
          page = [ params.fetch(:page, 1).to_i, 1 ].max
          per_page = params.fetch(:per_page, DEFAULT_PER_PAGE).to_i.clamp(1, MAX_PER_PAGE)
          logs = ordered(scope).includes(:user, :real_user, :company, :organization).offset((page - 1) * per_page).limit(per_page).to_a
          pay_period_subjects = AuditLogPresenter.preload_pay_period_subjects(logs)
          employee_names = AuditLogPresenter.preload_employee_names(logs)
          change_names = AuditChangeList.preload_names(logs)

          render json: {
            data: logs.map { |log| AuditLogSerializer.call(log, pay_period_subjects: pay_period_subjects, employee_names: employee_names,
              staff_organization_id: current_user.organization_id, change_names: change_names) },
            meta: {
              current_page: page,
              per_page: per_page,
              total_count: total,
              total_pages: (total.to_f / per_page).ceil,
              worker: worker_filter_payload
            }.compact
          }
        rescue ArgumentError
          render json: { error: "Invalid date format" }, status: :unprocessable_entity
        end

        def export
          scope = filtered_scope.reorder(nil)
          filename = "audit-history-#{Time.zone.today.iso8601}.csv"
          filename = "STAGING_#{filename}" if StagingOutboundPolicy.staging?
          response.headers["Content-Type"] = "text/csv; charset=utf-8"
          response.headers["Content-Disposition"] = %(attachment; filename="#{filename}")
          self.response_body = audit_csv_stream(scope)
        rescue ArgumentError
          render json: { error: "Invalid date format" }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/audit_logs/workers?company_id=…
        # The worker filter's choices: everyone on one client the person can
        # open, including people who left. Linked records (the same person
        # moved between W-2 and 1099) are one choice.
        def workers
          company = worker_scope_company
          return render json: { error: "Choose a client first." }, status: :unprocessable_entity unless company

          rows = Employee.where(company_id: company.id).order(:id).limit(WORKER_LIST_LIMIT)
            .pluck(:id, :first_name, :middle_name, :last_name, :status, :termination_date, :employment_type, :previous_employee_id)
          render json: { company_id: company.id, data: worker_choices(rows) }
        end

        private

        def worker_choices(rows)
          by_id = rows.index_by(&:first)
          rows.group_by { |row| chain_root(row, by_id) }.values.map do |records|
            records = records.sort_by(&:first)
            id, first, middle, last, status, left_on, = records.last
            kinds = records.map { |record| record[6] == "contractor" ? "contractor" : "employee" }
            notes = []
            notes << (left_on ? "Left #{left_on.strftime('%b %-d, %Y')}" : "Left") if status == "terminated"
            notes << "Inactive" if status == "inactive"
            notes << "#{records.size} records: #{kinds.join(', then ')}" if records.size > 1
            notes << "Contractor" if records.size == 1 && kinds == [ "contractor" ]
            { id: id, name: [ first, middle, last ].compact_blank.join(" "), sort: [ last.to_s.downcase, first.to_s.downcase, id ],
              status: status, left_on: left_on&.iso8601, record_ids: records.map(&:first), note: notes.join(" · ").presence }
          end.sort_by { |choice| choice[:sort] }.map { |choice| choice.except(:sort) }
        end

        def chain_root(row, by_id)
          seen = Set.new
          current = row
          while current && current[7] && by_id[current[7]] && seen.add?(current[0])
            current = by_id[current[7]]
          end
          current[0]
        end

        # The client whose workers may be listed or filtered: the requested
        # client (already checked by AuditLogAccessScope), or for people who
        # see one client at a time, the selected one.
        def worker_scope_company
          id = params[:company_id].presence || (current_company_id unless current_user.organization_admin?)
          return unless id

          company = Company.find_by(id: id.to_i)
          company if company && current_user.accessible_company_ids.include?(company.id)
        end

        # employee_id narrows history to one worker (and their linked
        # records), only on a client this person can open. A worker they
        # can't see answers exactly like one that doesn't exist.
        def resolve_worker_filter!
          return if params[:employee_id].blank?

          allowed = if params[:company_id].present? || !current_user.organization_admin?
            Array(worker_scope_company&.id)
          else
            current_user.accessible_company_ids
          end
          @worker_filter = Employee.find_by(id: params[:employee_id].to_i, company_id: allowed) if params[:employee_id].to_s.match?(/\A\d+\z/)
          return if @worker_filter

          render json: { error: "We couldn't find that worker.", code: "worker_not_found" }, status: :not_found
        end

        def worker_record_ids
          @worker_record_ids ||= begin
            ids = [ @worker_filter.id ]
            company = Employee.where(company_id: @worker_filter.company_id)
            loop do
              linked = company.where(id: company.where(id: ids).select(:previous_employee_id))
                .or(company.where(previous_employee_id: ids)).pluck(:id)
              break if (linked - ids).empty?

              ids |= linked
            end
            ids.sort
          end
        end

        def worker_history_scope
          worker_record_ids.map do |id|
            RecordActivityQuery.new(record_type: "employees", record_id: id, company_id: @worker_filter.company_id).call
          end.reduce { |combined, feed| combined.or(feed) }
        end

        def worker_filter_payload
          return unless @worker_filter

          { id: @worker_filter.id, name: @worker_filter.full_name, company_id: @worker_filter.company_id, record_ids: worker_record_ids }
        end

        def rls_system_reason
          "Read organization and authorized company audit events"
        end

        def authorize_security_history_access!
          return unless security_history_filters?
          return if current_user.organization_admin?

          render json: {
            error: "Organization admin access required for security history",
            details: { authorization: [ "Organization admin access required for security history" ] }
          }, status: :forbidden
        end

        def security_history_filters?
          params[:event_category] == "security" || params[:event_action].to_s.start_with?("authentication#")
        end

        def filtered_scope
          logs = @accessible_audit_logs
          unless current_user.organization_admin?
            logs = logs.where("event_category IS NULL OR event_category <> ?", "security")
              .where("action IS NULL OR action NOT LIKE ?", "authentication#%")
          end
          if params[:company_id].present?
            company_id = params[:company_id].to_i
            logs = logs.where(company_id: company_id)
          end

          if current_user.organization_admin? && params[:user_id].present?
            logs = logs.where(user_id: params[:user_id])
          end
          logs = logs.where(action: params[:event_action]) if params[:event_action].present?
          logs = search_scope(logs, params[:action_filter]) if params[:action_filter].present?
          if params[:record_type].present?
            definition = RecordActivityQuery::RECORD_TYPES[params[:record_type]]
            logs = definition ? logs.where(record_type: definition.fetch(:audit_aliases)) : logs.where("record_type ILIKE ?", "%#{AuditLog.sanitize_sql_like(params[:record_type])}%")
          end
          logs = logs.where(record_id: params[:record_id]) if params[:record_id].present?
          logs = logs.and(worker_history_scope) if @worker_filter
          logs = logs.where("created_at >= ?", Time.zone.parse(params[:from])) if params[:from].present?
          logs = logs.where("created_at <= ?", Time.zone.parse(params[:to])) if params[:to].present?
          # Last, so the document-access subquery only reads rows the worker,
          # date, action and record filters already kept.
          if params[:event_category].present?
            logs = if params[:event_category] == "document_access"
              document_access_scope(logs)
            else
              logs.where(event_category: params[:event_category])
            end
          end
          if params[:exclude_event_category].present?
            logs = if params[:exclude_event_category] == "document_access"
              logs.where.not(id: document_access_scope(logs).select(:id))
            else
              logs.where("event_category IS NULL OR event_category <> ?", params[:exclude_event_category])
            end
          end
          logs
        end

        # Words typed with spaces find actions kept as "pay_periods#approve",
        # and names find the entries about them.
        def search_scope(scope, text)
          typed = AuditLog.sanitize_sql_like(text.to_s.squish.first(200))
          scope.where("action ILIKE :action OR subject_name ILIKE :name", action: "%#{typed.tr(' ', '_')}%", name: "%#{typed}%")
        end

        def document_access_scope(scope)
          scope.where(
            DOCUMENT_ACCESS_SQL,
            document_category: "document_access",
            legacy_category: "export",
            legacy_action_pattern: LEGACY_DOCUMENT_ACCESS_PATTERN
          )
        end

        def resolve_access_scope!
          @accessible_audit_logs = AuditLogAccessScope.new(
            user: current_user,
            current_company_id: current_company_id,
            requested_company_id: params[:company_id],
            company_header_present: request.headers["X-Company-Id"].present?
          ).call
        rescue AuditLogAccessScope::NotAuthorizedError => e
          render json: {
            error: e.message,
            details: { authorization: [ e.message ] }
          }, status: :forbidden
        end

        def ordered(scope)
          scope.order(created_at: audit_order, id: audit_order)
        end

        def audit_order
          params[:sort_direction] == "asc" ? :asc : :desc
        end

        # Return an iterable response body so even a complete, multi-year
        # audit export has bounded memory use. The created_at/id cursor keeps
        # ordering stable when multiple events share a timestamp.
        def audit_csv_stream(scope)
          staging = StagingOutboundPolicy.staging?
          staff_organization_id = current_user.organization_id
          Enumerator.new do |stream|
            stream << CSV.generate_line([ StagingOutboundPolicy::LABEL ]) if staging
            stream << CSV.generate_line([ "Time", "Person", "Activity", "Actor email", "Role", "Category", "Affected record", "Technical action", "Record type", "Record ID", "Organization", "Client", "Before", "After", "IP address", "Written from", "Request ID", "Advanced details" ])
            cursor = nil

            loop do
              lines, cursor = TenantScope.as_system(reason: "Stream an authorized audit export batch") do
                audit_csv_batch(scope, cursor, staff_organization_id: staff_organization_id)
              end
              break if lines.empty?

              lines.each { |line| stream << line }
            end
          end
        end

        def audit_csv_batch(scope, cursor, staff_organization_id:)
          batch = export_batch(scope, cursor)
          return [ [], nil ] if batch.empty?

          pay_period_subjects = AuditLogPresenter.preload_pay_period_subjects(batch)
          employee_names = AuditLogPresenter.preload_employee_names(batch)
          change_names = AuditChangeList.preload_names(batch)
          lines = batch.map do |log|
            presenter = AuditLogPresenter.new(log, pay_period_subjects: pay_period_subjects, employee_names: employee_names, staff_view: true)
            changes = AuditChangeList.new(log, names: change_names)
            CSV.generate_line([
              log.created_at&.iso8601,
              log.actor_name.presence || log.user&.name || "System",
              presenter.headline,
              log.actor_email.presence || log.user&.email,
              log.actor_role.presence || log.user&.role,
              log.event_category,
              presenter.subject,
              log.action,
              log.record_type,
              log.record_id,
              log.organization&.name,
              log.company&.name,
              changes.cell(:before),
              changes.cell(:after),
              log.ip_address,
              changes.written_from,
              log.request_id,
              AuditPrivateText.clean(FilingFileDigest.redact_audit_metadata(log.action, log.staff_display_metadata(staff_organization_id: staff_organization_id))).to_json
            ].map { |value| CsvFormula.escape(value) })
          end
          last = batch.last
          [ lines, [ last.created_at, last.id ] ]
        end

        def export_batch(scope, cursor)
          relation = scope.includes(:user, :real_user, :company, :organization)
          if cursor
            operator = audit_order == :asc ? ">" : "<"
            relation = relation.where(
              "audit_logs.created_at #{operator} :created_at OR (audit_logs.created_at = :created_at AND audit_logs.id #{operator} :id)",
              created_at: cursor.first,
              id: cursor.last
            )
          end

          ordered(relation).limit(1_000).to_a
        end
      end
    end
  end
end
