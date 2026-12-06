# frozen_string_literal: true

module TaxWorkHours
  # GET /api/v1/payroll/work_choices (Work Choices v1): the client, category
  # and task choices Cornerstone Tax maintains. Signed and retried like the
  # work hours request, with the same secret.
  class ChoicesClient < Client
    PATH = "/api/v1/payroll/work_choices"
    CLIENT_STATUSES = %w[active archived merged].freeze

    def fetch
      get_signed(path: PATH, query: {})
    end

    private

    def parse(body)
      payload = JSON.parse(body.to_s)
      raise Error.new("bad_response", "not a JSON object") unless payload.is_a?(Hash)
      raise Error.new("bad_response", "schema #{payload['schema_version'].inspect}") unless payload["schema_version"].to_s.start_with?("1.")
      raise Error.new("bad_response", "revision missing") unless payload["catalog_revision"].is_a?(String) && payload["catalog_revision"].present?

      %w[clients categories tasks].each do |list|
        raise Error.new("bad_response", "#{list} missing") unless payload[list].is_a?(Array)
      end
      payload["clients"].each_with_index { |row, index| validate!(valid_client?(row), "client", index) }
      payload["categories"].each_with_index { |row, index| validate!(valid_category?(row), "category", index) }
      payload["tasks"].each_with_index { |row, index| validate!(valid_task?(row), "task", index) }
      payload
    rescue JSON::ParserError
      raise Error.new("bad_response", "not JSON")
    end

    def validate!(valid, label, index)
      raise Error.new("bad_response", "#{label} #{index + 1} is incomplete") unless valid
    end

    def named?(row)
      row.is_a?(Hash) && row["id"].is_a?(Integer) && row["name"].is_a?(String) && row["name"].strip.present?
    end

    def valid_client?(row)
      named?(row) && CLIENT_STATUSES.include?(row["status"]) &&
        (row["merged_into_client_id"].nil? || row["merged_into_client_id"].is_a?(Integer)) &&
        (row["current_client_id"].nil? || row["current_client_id"].is_a?(Integer))
    end

    def valid_category?(row)
      named?(row) && [ true, false ].include?(row["is_active"])
    end

    def valid_task?(row)
      named?(row) && row["category_id"].is_a?(Integer) && [ true, false ].include?(row["is_active"])
    end
  end
end
