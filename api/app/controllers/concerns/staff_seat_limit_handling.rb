# frozen_string_literal: true

module StaffSeatLimitHandling
  extend ActiveSupport::Concern

  private

  def seat_limit_override_requested?
    raw = if params.key?(:override_seat_limit)
      params[:override_seat_limit]
    elsif params[:user].is_a?(ActionController::Parameters) && params[:user].key?(:override_seat_limit)
      params[:user][:override_seat_limit]
    elsif params[:tax_staff_access_grant].is_a?(ActionController::Parameters) && params[:tax_staff_access_grant].key?(:override_seat_limit)
      params[:tax_staff_access_grant][:override_seat_limit]
    end
    raw == true || raw == "true"
  end

  def seat_limit_override_reason
    user_params = params[:user]
    grant_params = params[:tax_staff_access_grant]
    raw = params[:override_reason].presence ||
      params[:reason].presence ||
      (user_params.is_a?(ActionController::Parameters) ? (user_params[:override_reason].presence || user_params[:reason].presence) : nil) ||
      (grant_params.is_a?(ActionController::Parameters) ? (grant_params[:override_reason].presence || grant_params[:reason].presence) : nil)
    raw.is_a?(String) ? raw.strip : ""
  end

  def render_staff_seat_limit_reached(error)
    render json: {
      error: error.message,
      code: error.code,
      **error.details
    }, status: :unprocessable_entity
  end
end
