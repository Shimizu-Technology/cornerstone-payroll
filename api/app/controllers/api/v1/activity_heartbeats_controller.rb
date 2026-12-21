# frozen_string_literal: true

module Api
  module V1
    # Receives lightweight, privacy-safe presence heartbeats from signed-in staff
    # and client users. Only allowlisted area names, an authorized company_id,
    # and an optional pay_period_id are accepted — never query strings, SSNs,
    # amounts, or form content. Writes are throttled on User so requests stay cheap.
    class ActivityHeartbeatsController < ApplicationController
      skip_before_action :track_authenticated_user_activity

      def create
        return render json: { error: "Not authenticated" }, status: :unauthorized unless current_user
        return head :no_content if view_as_requested? || Current.view_as_grant
        return head :no_content if current_user.employee? || current_user.portal_employee? || current_user.tax_only? ||
          current_user.tax_client? || current_user.time_supervisor? || current_user.website_editor?
        return head :no_content if WriteMaintenance.enabled?

        area = ActivityPresence::Areas.normalize(params[:area], client: current_user.client?)
        company_id = resolve_heartbeat_company_id
        pay_period_id = resolve_heartbeat_pay_period_id(area: area, company_id: company_id)

        current_user.record_presence_heartbeat!(
          area: area,
          company_id: company_id,
          pay_period_id: pay_period_id
        )

        head :no_content
      rescue ActiveRecord::ActiveRecordError => e
        Rails.logger.warn("[ActivityHeartbeat] Failed for user=#{current_user&.id}: #{e.message}")
        head :no_content
      end

      private

      def resolve_heartbeat_company_id
        raw = params[:company_id].presence
        if raw.present?
          authorized_explicit_company_id(raw.to_s)
        elsif request.headers["X-Company-Id"].present?
          authorized_explicit_company_id(request.headers["X-Company-Id"].to_s)
        else
          current_company_id
        end
      end

      def resolve_heartbeat_pay_period_id(area:, company_id:)
        return nil unless company_id.present? && ActivityPresence::Areas.pay_run_area?(area)

        raw = params[:pay_period_id].to_s
        return nil unless raw.match?(/\A[1-9]\d{0,18}\z/)

        period_id = raw.to_i
        return nil if period_id > 2**63 - 1

        exists = TenantScope.with_company(company_id) do
          PayPeriod.exists?(id: period_id, company_id: company_id)
        end
        exists ? period_id : nil
      end
    end
  end
end
