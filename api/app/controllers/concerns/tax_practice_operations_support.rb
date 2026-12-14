# frozen_string_literal: true

# Shared by the Operations Boards and Daily Task Board controllers (#977),
# which inherit Api::V1::TaxPractice::BaseController: bounded parameters,
# ChST dates, logged filter refusals, and the refusal codes for the
# database guards (PracticeOperationsGuards).
module TaxPracticeOperationsSupport
  extend ActiveSupport::Concern

  PER_PAGE = 50
  MAX_PER_PAGE = 200
  # Database guard error prefix => refusal code.
  GUARD_REFUSALS = {
    "practice_operation_legacy_readonly" => "legacy_readonly",
    "practice_operation_payroll_category_refused" => "payroll_category_refused",
    "practice_operation_dependencies_incomplete" => "dependencies_incomplete",
    "practice_operation_dependents_done" => "dependents_done",
    "practice_operation_dependency_invalid" => "dependency_invalid",
    "practice_operation_reference_invalid" => "reference_invalid"
  }.freeze
  LEGACY_ERROR = "Migrated history is read-only"

  private

  def bounded_integer(value, min, max)
    return nil if value.blank?

    integer = Integer(value.to_s, 10)
    integer if integer.between?(min, max)
  rescue ArgumentError
    nil
  end

  # An ISO date (YYYY-MM-DD) from 2000 to 2100, or nil.
  def iso_date(value)
    text = value.to_s
    return nil unless text.match?(TaxPracticeRecord::ISO_DATE)

    date = Date.iso8601(text)
    date if PracticeDailyTask::DATES.cover?(date)
  rescue Date::Error
    nil
  end

  def page_params
    page = bounded_integer(params[:page], 1, 10_000) || 1
    per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
    [ page, per_page ]
  end

  # A filter value outside what the endpoint accepts: logged with the
  # filter's name (never its value) and refused.
  def refuse_filter(key)
    tax_audit("read", metadata: { invalid_filter: key.to_s })
    render json: { error: "Invalid #{key} filter", code: "invalid_filter" }, status: :unprocessable_content
    nil
  end

  # Positive bigint IDs from a list parameter, or nil when any isn't one.
  def id_list(value, maximum)
    list = value.is_a?(Array) ? value : nil
    return nil if list.nil? || list.size > maximum

    ids = list.map { |id| tax_record_id(id) }
    ids if ids.none?(&:nil?)
  end

  def guard_refusal_code(error)
    message = error.message.to_s
    GUARD_REFUSALS.find { |prefix, _code| message.include?(prefix) }&.last
  end

  # A statement PostgreSQL refused: a guard refusal or a unique conflict is
  # a logged 422 with its code; anything else is logged as an error and
  # raised, so no database failure leaves without a Tax audit entry.
  def render_database_refusal(error, resource_type:, message:, conflict_code: "conflict", metadata: {})
    code = guard_refusal_code(error) || (conflict_code if error.is_a?(ActiveRecord::RecordNotUnique))
    unless code
      record_tax_audit!("mutation", outcome: "error", http_status: 500, reason: "Database error", resource_type: resource_type,
        metadata: metadata.merge(error_class: error.class.name))
      raise error
    end

    render_tax_refused(code: code, resource_type: resource_type, error: message, metadata: metadata)
  end

  def render_legacy_refused(record)
    render_tax_refused(code: "legacy_readonly", resource_type: record.class.name, error: LEGACY_ERROR,
      metadata: { record_id: record.id })
  end

  def changed_fields(record)
    (record.saved_changes.keys - %w[id created_at updated_at]).sort
  end
end
