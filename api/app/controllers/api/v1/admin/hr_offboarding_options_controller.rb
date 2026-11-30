# frozen_string_literal: true

module Api
  module V1
    module Admin
      class HrOffboardingOptionsController < BaseController
        before_action :skip_default_audit_log!
        rescue_from ModuleSwitch::Off do
          head :not_found
        end

        def show
          response.headers["Cache-Control"] = "private, no-store"
          return head :no_content unless ModuleSwitch.on?(current_company, HrTaskSources::KEY)

          render_options
        end

        def update
          Company.transaction do
            Company.lock.find(current_company_id)
            revalidate_current_company_write_access!
            ModuleSwitch.with_open!(current_company, HrTaskSources::KEY) do
              items = params[:property_items]
              owner = params[:support_order_owner]
              unless items.is_a?(Array) && items.all?(String) && owner.in?(%w[client cornerstone])
                next render json: { error: "Supply property items and a support order owner" }, status: :unprocessable_content
              end

              save_option!("property_return", items: items.map(&:strip).reject(&:empty?).uniq)
              save_option!("support_order_notice", owner_party: owner)
              AuditLog.record!(user: current_user, company_id: current_company_id, organization_id: current_company.organization_id,
                action: "hr_offboarding_options#updated", record_type: "Company", record_id: current_company_id,
                event_category: "configuration", metadata: { property_item_count: items.size, support_order_owner: owner })
              render_options
            end
          end
        rescue ActiveRecord::RecordInvalid => error
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_content
        end

        private

        def options
          CompanyHrTaskOption.where(company_id: current_company_id, task_key: %w[property_return support_order_notice])
        end

        def save_option!(key, **attributes)
          options.find_or_initialize_by(task_key: key).update!(**attributes)
        end

        def render_options
          by_key = options.index_by(&:task_key)
          render json: { property_items: by_key["property_return"]&.items || [],
                         support_order_owner: by_key["support_order_notice"]&.owner_party || "client" }
        end
      end
    end
  end
end
