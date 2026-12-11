# frozen_string_literal: true

module TaxWorkHours
  # GET /api/v1/payroll/work_choices (Work Choices v1): the client, category
  # and task choices Cornerstone Tax maintains. Signed and retried like the
  # work hours request, with the same secret. It can run in a web request (an
  # administrator's refresh), so it gives up sooner than the hours import.
  class ChoicesClient < Client
    PATH = "/api/v1/payroll/work_choices"
    CLIENT_STATUSES = %w[active archived merged].freeze
    READ_TIMEOUT = 8
    TOTAL_DEADLINE = 15
    NAME_MAX = 240

    def fetch
      get_signed(path: PATH, query: {})
    end

    private

    def error_subject
      :choices
    end

    def parse(body)
      payload = JSON.parse(body.to_s)
      raise error("bad_response", "not a JSON object") unless payload.is_a?(Hash)
      raise error("bad_response", "schema #{payload['schema_version'].inspect}") unless payload["schema_version"].to_s.start_with?("1.")
      raise error("bad_response", "revision missing") unless payload["catalog_revision"].is_a?(String) && payload["catalog_revision"].present?

      %w[clients categories tasks].each do |list|
        raise error("bad_response", "#{list} missing") unless payload[list].is_a?(Array)
      end
      seen = Set.new
      payload["clients"].each_with_index { |row, index| validate!(valid_client?(row), "client", index, row, seen) }
      payload["categories"].each_with_index { |row, index| validate!(valid_category?(row), "category", index, row, seen) }
      payload["tasks"].each_with_index { |row, index| validate!(valid_task?(row), "task", index, row, seen) }
      payload
    rescue JSON::ParserError
      raise error("bad_response", "not JSON")
    end

    # A feed Payroll can't mirror is refused whole, here, so the refresh
    # records a clean failure instead of failing halfway through a write.
    def validate!(valid, label, index, row, seen)
      raise error("bad_response", "#{label} #{index + 1} is incomplete") unless valid
      raise error("bad_response", "#{label} #{row['id']} is listed twice") unless seen.add?([ label, row["id"] ])
    end

    def named?(row)
      row.is_a?(Hash) && row["id"].is_a?(Integer) && row["id"].positive? &&
        row["name"].is_a?(String) && row["name"].strip.present? && row["name"].strip.length <= NAME_MAX
    end

    def optional_id?(value)
      value.nil? || (value.is_a?(Integer) && value.positive?)
    end

    def optional_iso_time?(value)
      return true if value.nil?
      return false unless value.is_a?(String) && value.present?

      Time.iso8601(value)
      true
    rescue ArgumentError
      false
    end

    def valid_client?(row)
      named?(row) && CLIENT_STATUSES.include?(row["status"]) &&
        optional_id?(row["merged_into_client_id"]) && optional_id?(row["current_client_id"]) &&
        optional_iso_time?(row["status_effective_at"])
    end

    def valid_category?(row)
      named?(row) && [ true, false ].include?(row["is_active"])
    end

    def valid_task?(row)
      named?(row) && row["category_id"].is_a?(Integer) && row["category_id"].positive? && [ true, false ].include?(row["is_active"])
    end
  end
end
