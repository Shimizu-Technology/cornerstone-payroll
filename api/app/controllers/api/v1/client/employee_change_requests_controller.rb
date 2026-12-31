# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeChangeRequestsController < BaseController
        include ClientBirthDatePrivacy

        SENSITIVE_PAYLOAD_KEYS = %w[ssn ssn_encrypted contractor_ein sensitive_payload_encrypted].freeze
        # Hidden from view-only people, who see who asked, who decided and the dates.
        PAY_KEYS = %w[pay_rate wage_rates].freeze

        before_action -> { response.headers["Cache-Control"] = "private, no-store" }
        before_action :set_change_request, only: [ :show, :approve, :reject ]

        rescue_from EmployeeChangeRequest::Cancelled do |error|
          render json: { error: error.message }, status: :conflict
        end

        rescue_from EmployeeProfileIdentity::LinkCheckUnavailable do |error|
          render json: { error: error.message }, status: :service_unavailable
        end

        def index
          requests = visible_requests
                                          .includes(:employee, :requested_by, :reviewed_by)
                                          .recent_first

          requests = requests.where(status: params[:status]) if params[:status].present?
          if (search = params[:search].to_s.strip.presence)
            query = "%#{ActiveRecord::Base.sanitize_sql_like(search)}%"
            requests = requests.joins(:employee).where(
              "employees.first_name ILIKE :q OR employees.last_name ILIKE :q OR CONCAT_WS(' ', employees.first_name, employees.last_name) ILIKE :q",
              q: query
            )
          end

          requests = bounded_page(requests)

          render json: { data: requests.map { |request| serialize_change_request(request) }, meta: bounded_page_meta(requests).merge(profile_requests_enabled: profile_requests_enabled?) }
        end

        def show
          render json: { data: serialize_change_request(@change_request, include_payloads: true) }
        end

        def contact_changes
          return head :not_found unless profile_requests_enabled?

          changes = bounded_page(EmployeeContactChangeToConfirm.where(company_id: current_company_id)
            .includes(:employee, :changed_by).recent_first)
          render json: { data: changes.map(&:as_activity_json), meta: bounded_page_meta(changes) }
        end

        # Piece 2b (approval-first only): ask for a raise, say someone left,
        # or ask to bring someone back. View As and view-only people are
        # refused before this runs (ClientPortalAccess, ViewAsReadOnly).
        def create
          employee = Employee.find_by(id: params[:employee_id], company_id: current_company_id)
          return render json: { error: "Employee not found" }, status: :not_found unless employee

          # A company due to switch to client-managed switches now, before
          # anything is written, as Client::EmployeesController does.
          if ClientOperatingProfiles::LifecycleModeActivationService.ensure_attempted!(current_company)&.activated?
            return render json: {
              error: "Your company now makes these changes itself. Reload the page and use the buttons on the person's page.",
              code: "lifecycle_mode_changed", employee_lifecycle_mode: "client_managed"
            }, status: :conflict
          end

          change_request = nil
          ActiveRecord::Base.transaction do
            locked_company = Company.lock.find(current_company_id)
            PlatformEntitlements.require_module!(locked_company, PlatformEntitlements::CLIENT_PORTAL_MODULE)
            revalidate_client_company_write_access!
            change_request = ClientPeopleRequest.new(
              employee: employee, actor: current_user, company: locked_company,
              attributes: params.permit(:kind, :requested_effective_on, :pay_rate, :reason_category, :note).to_h,
              expected_lifecycle_mode: params[:expected_lifecycle_mode]
            ).create!
            AuditLog.record!(
              user: current_user, company_id: current_company_id, action: "employee_change_requests#create",
              record_type: "employee_change_requests", record_id: change_request.id, subject_name: employee.full_name,
              metadata: { employee_id: employee.id, request_kind: change_request.request_kind,
                          requested_effective_on: change_request.requested_effective_on&.iso8601 },
              ip_address: request.remote_ip, user_agent: request.user_agent
            )
          end
          render json: { data: serialize_change_request(change_request.reload, include_payloads: true),
                         message: created_message(change_request) }, status: :created
        rescue ClientPeopleRequest::Refused => e
          payload = { error: e.message, code: e.code }
          payload[:details] = { e.field => [ e.message ] } if e.field
          payload[:waiting_request] = e.waiting if e.waiting
          render json: payload, status: e.status
        end

        def approve
          decide(:apply!)
        end

        def reject
          decide(:reject!)
        end

        private

        def decide(action)
          return head :not_found unless profile_requests_enabled? && @change_request.profile_address?

          EmployeeChangeRequest.transaction do
            @change_request.public_send(action, actor: current_user, review_notes: params[:review_notes].to_s.presence)
            AuditLog.record!(
              user: current_user, company_id: current_company_id, action: "employee_change_requests##{action_name}",
              record_type: "employee_change_requests", record_id: @change_request.id,
              metadata: { employee_id: @change_request.employee_id }, ip_address: request.remote_ip, user_agent: request.user_agent
            )
          end
          render json: { data: serialize_change_request(@change_request, include_payloads: true) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        def created_message(change_request)
          firm = current_company.organization&.name.presence || "Your payroll firm"
          name = change_request.employee.first_name
          date = EmployeeChangeRequestApprovalCheck.day(change_request.requested_effective_on)
          what = if change_request.termination?
            "#{firm} now has #{name}'s last day (#{date}). They'll take #{name} off payroll after that day"
          elsif change_request.rehire?
            "#{firm} now has your request to bring #{name} back on #{date}. They'll put #{name} back on payroll"
          else
            "#{firm} now has #{name}'s raise, starting #{date}. They'll check it and put it on payroll"
          end
          "#{what}. You'll see it on #{name}'s page and in Change requests when it's done. There's nothing else you need to do."
        end

        def profile_requests_enabled?
          return @profile_requests_enabled if defined?(@profile_requests_enabled)

          @profile_requests_enabled = CompanyFeatures.for(current_company).employee_portal_feature?(:profile_requests)
        end

        def visible_requests
          company_requests = EmployeeChangeRequest.for_company(current_company_id)
          own_requests = company_requests.without_w4.where(requested_by_id: current_user.id)
          # Raises, leavings and returns asked from the person's page are shown to
          # everyone at the company, so nobody asks twice; pay stays hidden from
          # view-only people (serialize_change_request).
          people_requests = company_requests.where(request_kind: EmployeeChangeRequest::LIFECYCLE_KINDS)
            .or(company_requests.where(request_kind: "update").where.not(requested_effective_on: nil))
          visible = own_requests.or(people_requests)
          if profile_requests_enabled?
            visible = visible.or(company_requests.where(id: company_requests.profile_addresses.select(:id)))
          end
          if ModuleSwitch.on?(current_company, W4PaperEntryService::KEY)
            visible = visible.or(company_requests.w4)
          end
          visible
        end

        def set_change_request
          @change_request = visible_requests.find_by(id: params[:id])
          return if @change_request

          if !ModuleSwitch.on?(current_company, W4PaperEntryService::KEY) &&
              EmployeeChangeRequest.w4.for_company(current_company_id).exists?(id: params[:id])
            return render json: { error: "Digital W-4 is not enabled for this company", code: "module_switched_off" }, status: :not_found
          end
          render json: { error: "Change request not found" }, status: :not_found
        end

        def serialize_change_request(change_request, include_payloads: false)
          if change_request.w4?
            timing = change_request.w4_timing
            return {
              id: change_request.id, company_id: current_company_id, status: change_request.status, request_kind: "w4", can_review: false,
              employee_id: change_request.employee_id, employee_name: change_request.employee.full_name,
              created_at: change_request.created_at, reviewed_at: change_request.reviewed_at, received_on: timing.received_on,
              due_on: timing.due_on, apply_by_pay_date: timing.timing.apply_by&.pay_date,
              can_attach_w4_scan: include_payloads && change_request.pending? && change_request.employee_w4_signature_id.nil? &&
                !current_user.client_viewer? && Current.view_as_grant.nil? &&
                ModuleSwitch.on?(current_company, EmployeeSignedFormUpload::SWITCH_KEY) &&
                ModuleSwitch.on?(current_company, "hr.checklists.client_view")
            }
          end

          payload = {
            id: change_request.id,
            company_id: current_company_id,
            status: change_request.status,
            request_kind: change_request.request_kind,
            profile_address: change_request.profile_address?,
            note_visible_to_employee: change_request.requested_by_link_id.present?,
            employee_id: change_request.employee_id,
            employee_name: change_request.employee.full_name,
            requested_by_id: change_request.requested_by_id,
            requested_by_name: change_request.requested_by&.name,
            reviewed_by_id: change_request.reviewed_by_id,
            reviewed_by_name: change_request.reviewed_by&.name,
            request_notes: hide_people_note?(change_request) ? nil : change_request.request_notes,
            review_notes: hide_people_note?(change_request) ? nil : change_request.review_notes,
            created_at: change_request.created_at,
            reviewed_at: change_request.reviewed_at,
            requested_effective_on: change_request.requested_effective_on,
            people_request_kind: people_request_kind(change_request),
            # A contractor's W-9 details, which the firm checks like a W-4.
            carries_w9: change_request.proposed_changes.to_h.keys.intersect?(%w[w9_on_file contractor_ein])
          }

          if include_payloads && change_request.profile_address?
            fields = change_request.proposed_changes.keys
            current_values = change_request.pending? ? change_request.employee.slice(*fields) : change_request.original_values
            payload[:original_values] = current_values.slice(*fields)
            payload[:proposed_changes] = change_request.proposed_changes.slice(*fields)
            payload[:can_review] = profile_requests_enabled? && change_request.pending? && !current_user.client_viewer? &&
              !change_request.same_person_reviewer?(current_user)
          elsif include_payloads
            payload[:proposed_changes] = hide_pay(hide_birth_dates(sanitize_payload(change_request.proposed_changes)))
            payload[:original_values] = hide_pay(hide_birth_dates(sanitize_payload(change_request.visible_original_values)))
            payload[:direct_changes_applied] = visible_applied_changes(change_request)
            payload[:applied_effective_on] = change_request.applied_effective_on if change_request.raise_request?
          end

          payload
        end

        def visible_applied_changes(change_request)
          changes = hide_pay(hide_birth_dates(sanitize_payload(change_request.direct_changes_applied)))
          return changes unless change_request.raise_request? && changes.is_a?(Hash) && changes["wage_rates"].present?

          visible_ids = change_request.employee.wage_rates_on(PayrollBusinessClock.today).map(&:id)
          changes.merge("wage_rates" => changes["wage_rates"].select { |job| visible_ids.include?(job["id"]) })
        end

        def people_request_kind(change_request)
          return change_request.request_kind if change_request.lifecycle_request?

          "raise" if change_request.raise_request?
        end

        # A note on any request that changes pay may name the amount, and a
        # note on a leaving or return request may say why someone left or
        # what they'll be paid, so a view-only person sees neither, including
        # on a request they made back when they were a manager.
        def hide_people_note?(change_request)
          current_user.client_viewer? && (change_request.compensation_requested? || change_request.lifecycle_request?)
        end

        # A view-only person never sees pay on a request: they see what was
        # asked for and when, not the amount.
        def hide_pay(values)
          return values unless current_user.client_viewer? && values.is_a?(Hash)

          values.reject { |key, _| PAY_KEYS.include?(key.to_s) }
        end

        def sanitize_payload(value)
          case value
          when Hash
            value.each_with_object({}) do |(key, nested_value), sanitized|
              sanitized[key] = if SENSITIVE_PAYLOAD_KEYS.include?(key.to_s)
                "[REDACTED]"
              else
                sanitize_payload(nested_value)
              end
            end
          when Array
            value.map { |nested_value| sanitize_payload(nested_value) }
          else
            value
          end
        end
      end
    end
  end
end
