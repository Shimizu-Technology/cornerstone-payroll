# frozen_string_literal: true

# Shared request-parameter parsing and 422 handling for optimistic locking
# (`lock_version`) across controllers that require the caller's reviewed
# record version before updating or toggling a record.
module OptimisticLockVersion
  extend ActiveSupport::Concern

  class Invalid < StandardError
    attr_reader :code

    def initialize(message, code: nil)
      @code = code
      super(message)
    end
  end

  included do
    rescue_from Invalid do |error|
      payload = { errors: [ error.message ] }
      payload[:code] = error.code if error.code
      render json: payload, status: :unprocessable_entity
    end
  end

  private

  def expected_lock_version_param(nested_key = nil)
    nested = nested_key && params[nested_key].respond_to?(:key?) ? params[nested_key] : nil
    raw = if nested&.key?(:lock_version)
      nested[:lock_version]
    elsif params.key?(:lock_version)
      params[:lock_version]
    end
    parse_expected_lock_version!(raw)
  end

  def parse_expected_lock_version!(raw)
    if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)
      raise Invalid.new("Refresh and try again: this request is missing the record's current version.",
        code: "lock_version_required")
    end

    case raw
    when Integer
      raise Invalid, "Lock version must be a whole number zero or greater." if raw.negative?

      raw
    when String
      raise Invalid, "Lock version must be a whole number zero or greater." unless raw.match?(/\A\d+\z/)

      raw.to_i
    else
      raise Invalid, "Lock version must be a whole number zero or greater."
    end
  end
end
