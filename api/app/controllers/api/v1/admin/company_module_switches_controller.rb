# frozen_string_literal: true

module Api
  module V1
    module Admin
      class CompanyModuleSwitchesController < BaseController
        before_action :load_module_company!
        before_action :require_module_access!

        def show
          render_status
        end

        def update
          unless [ true, false ].include?(params[:on]) && params.key?(:expected_id) &&
              (params[:expected_id].nil? || params[:expected_id].is_a?(Integer))
            raise ModuleSwitch::Invalid, "Supply the requested state and the last activation ID"
          end

          options = { actor: current_user, expected_id: params[:expected_id] }
          if params[:on]
            checks = params[:checks]
            checks = checks.to_unsafe_h if checks.is_a?(ActionController::Parameters)
            ModuleSwitch.turn_on!(@module_company, params[:key], **options, checks: checks || {}, catch_up_from: params[:catch_up_from])
          else
            ModuleSwitch.turn_off!(@module_company, params[:key], **options, reason: params[:reason])
          end
          render_status
        rescue ModuleSwitch::Conflict => error
          render json: { error: error.message }, status: :conflict
        rescue ModuleSwitch::Forbidden => error
          render json: { error: error.message }, status: :forbidden
        rescue ModuleSwitch::Invalid, ActiveRecord::RecordInvalid => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        private

        # Treat a route or header outside the user's tenant as a missing resource.
        def require_explicit_company_access
          return if Current.view_as_grant || current_user.nil?

          requested = request.headers["X-Company-Id"]
          return if requested.nil?

          @current_company_id = authorized_explicit_company_id(requested)
          render json: { error: "Company not found" }, status: :not_found unless @current_company_id
        end

        def rls_company_id
          requested = params[:company_id].to_s
          return unless requested.match?(/\A[1-9]\d{0,18}\z/) && requested.to_i <= 2**63 - 1
          return unless current_user&.can_access_company?(requested.to_i)
          return if request.headers["X-Company-Id"].present? && current_company_id != requested.to_i

          requested
        end

        def load_module_company!
          skip_default_audit_log!
          response.headers["Cache-Control"] = "private, no-store"
          @module_company = Company.find_by(id: rls_company_id)
          return if @module_company

          render json: { error: "Company not found" }, status: :not_found
        end

        def require_module_access!
          return if ModuleSwitch.allowed?(current_user, @module_company) && !Current.view_as_grant

          render json: { error: "Staff administrator access required" }, status: :forbidden
        end

        def render_status
          practice = @module_company.practice_copy?
          histories = ModuleSwitch::KEYS.index_with do |key|
            next [] if practice

            CompanyModuleSwitch.where(company: @module_company, key: key).order(id: :desc).limit(5).to_a
          end
          people = histories.values.flatten.flat_map { |row| [ row.turned_on_by_id, row.turned_off_by_id ] }.compact.uniq
          names = User.where(id: people).pluck(:id, :name).to_h
          missed = practice ? {} : missed_notifications

          render json: {
            practice_copy: practice,
            guam_today: PayrollBusinessClock.today.iso8601,
            modules: histories.map do |key, rows|
              parent = ModuleSwitch::PARENTS[key]
              {
                key: key, label: ModuleSwitch::LABELS.fetch(key), on: rows.first&.open? == true, latest_id: rows.first&.id,
                parent_label: ModuleSwitch::LABELS[parent], parent_on: parent.nil? || histories.fetch(parent).first&.open? == true,
                required_checks: ModuleSwitch::CHECKS.fetch(key, {}),
                activation_blocker: ("PTO handoff requires an effective payroll PTO setting." if key == "hr.pto_handoff"),
                missed_notifications: missed.fetch(key, 0),
                history: rows.flat_map { |row| changes_for(row, names) }.first(5)
              }
            end
          }
        end

        def missed_notifications
          PortalNotificationDelivery.joins(portal_notification_event: :module_switch)
            .where(portal_notification_deliveries: { company_id: @module_company.id, skip_reason: "module_switched_off" })
            .group("company_module_switches.key").count
        end

        def changes_for(row, names)
          started = { id: row.id, on: true, at: row.turned_on_at, by: names[row.turned_on_by_id],
                      checks: row.checks, catch_up_from: row.catch_up_from }
          return [ started ] if row.open?

          [ { id: row.id, on: false, at: row.turned_off_at, by: names[row.turned_off_by_id], reason: row.off_reason }, started ]
        end
      end
    end
  end
end
