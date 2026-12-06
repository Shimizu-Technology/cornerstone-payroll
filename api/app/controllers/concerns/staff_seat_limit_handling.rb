# frozen_string_literal: true

module StaffSeatLimitHandling
  extend ActiveSupport::Concern

  private

  def seat_limit_override_requested?
    raw = if params.key?(:override_seat_limit)
      params[:override_seat_limit]
    elsif params[:user].is_a?(ActionController::Parameters) && params[:user].key?(:override_seat_limit)
      params[:user][:override_seat_limit]
    end
    ActiveModel::Type::Boolean.new.cast(raw) == true
  end

  def seat_limit_override_reason
    raw = params[:override_reason].presence ||
      params[:reason].presence ||
      (params[:user].is_a?(ActionController::Parameters) ? (params[:user][:override_reason].presence || params[:user][:reason].presence) : nil)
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
