# frozen_string_literal: true

module Api
  module V1
    module Admin
      class HrOffboardingOptionsController < BaseController
        before_action :skip_default_audit_log!
        before_action -> { response.headers["Cache-Control"] = "private, no-store" }
        rescue_from ModuleSwitch::Off do
          render json: { error: "HR checklists are turned off" }, status: :not_found
        end

        def show
          raise ModuleSwitch::Off unless ModuleSwitch.on?(current_company, HrTaskSources::KEY)

          render_options
        end

        def update
          Company.transaction do
            company = Company.lock.find(current_company_id)
            revalidate_current_company_write_access!(company: company)
            ModuleSwitch.with_open!(company, HrTaskSources::KEY) do
              items = params[:property_items]
              owner = params[:support_order_owner]
              unless items.is_a?(Array) && items.all?(String) && owner.in?(%w[client cornerstone])
                next render json: { error: "Supply property items and a support order owner" }, status: :unprocessable_entity
              end

              items = items.map(&:strip).reject(&:empty?).uniq
              save_option!("property_return", items: items)
              save_option!("support_order_notice", owner_party: owner)
              AuditLog.record!(user: current_user, company_id: current_company_id, organization_id: company.organization_id,
                action: "hr_offboarding_options#updated", record_type: "Company", record_id: current_company_id,
                event_category: "configuration", metadata: { property_items: items, property_item_count: items.size, support_order_owner: owner })
              render_options
            end
          end
        rescue ActiveRecord::RecordInvalid => error
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        private

        def view_as_unavailable
          render json: { error: "Offboarding settings are unavailable in a support view", code: "view_as_unavailable" }, status: :forbidden
        end

        def require_explicit_company_access
          return if Current.view_as_grant || current_user.nil?

          target = params[:company_id].to_s
          header = request.headers["X-Company-Id"]
          if header && header != target
            return render json: { error: "Company context does not match the requested client" }, status: :forbidden
          end

          @current_company_id = authorized_explicit_company_id(target)
          render json: { error: "You do not have access to this company" }, status: :forbidden unless @current_company_id
        end

        def options
          CompanyHrTaskOption.where(company_id: current_company_id, task_key: %w[property_return support_order_notice])
        end

        def save_option!(key, **attributes)
          options.find_or_initialize_by(task_key: key).update!(**attributes)
        end

        def render_options
          by_key = options.index_by(&:task_key)
          render json: { can_manage_offboarding: StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company),
                         property_items: by_key["property_return"]&.items || [],
                         support_order_owner: by_key["support_order_notice"]&.owner_party || "client" }
        end
      end
    end
  end
end
