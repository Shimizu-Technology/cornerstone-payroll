# frozen_string_literal: true

require "csv"

# Bulk Tax Client CSV import (#971): a dry-run preview and an execute step
# over the same parsing and checks, run inside the organization's Tax staff
# scope.
#
# - import_mode "onboarding" (the default) or "sample_onboarding": a firm's
#   client list, or a sample one, on any organization.
# - import_mode "live_migration": real client records migrated from another
#   system, which may carry legacy_source_id. Refused on a demo organization,
#   and a legacy_source_id column needs this mode, so a migration file can
#   never land in a demo organization under another mode.
#
# The file must be UTF-8 text with no NUL bytes (a byte order mark is
# ignored), at most MAX_BYTES and MAX_ROWS data rows. Each row is validated as
# a TaxClient and checked for duplicates within the file and against the
# organization's existing clients (archived ones included) by email, name and
# legacy_source_id. Execute
# imports nothing while any row fails unless skip_invalid_rows is set, and
# then imports only the rows that pass. Dates of birth and bank details are
# never imported from a CSV.
class TaxClientCsvImport
  class Refused < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  MODES = %w[onboarding sample_onboarding live_migration].freeze
  LIVE_MIGRATION = "live_migration"
  MAX_BYTES = 1.megabyte
  MAX_ROWS = 2_000
  TEXT_COLUMNS = %w[
    client_type first_name last_name business_name email phone mailing_address filing_status
    notification_preference spouse_name changes_from_prior_year other_income comments legacy_source_id
  ].freeze
  BOOLEAN_COLUMNS = %w[has_tax_returns is_new_client has_prior_year_return has_crypto_transactions denied_eic_actc].freeze
  INTEGER_COLUMNS = %w[denied_eic_actc_year].freeze
  COLUMNS = (TEXT_COLUMNS + BOOLEAN_COLUMNS + INTEGER_COLUMNS).freeze
  # A duplicate key's kind => how a row error names it.
  KEY_LABELS = { "email" => "email", "legacy" => "legacy_source_id", "individual" => "name", "business" => "name" }.freeze
  TRUE_VALUES = %w[true t yes y 1].freeze
  FALSE_VALUES = %w[false f no n 0].freeze

  Row = Struct.new(:number, :attributes, :errors, :client, keyword_init: true) do
    def valid?
      errors.empty?
    end
  end

  attr_reader :organization, :mode, :rows

  def initialize(organization:, upload:, mode: nil)
    @organization = organization
    @mode = mode.presence || "onboarding"
    @upload = upload
    @rows = []
  end

  # parse! then check!, for the dry run.
  def preview
    parse!
    check!
  end

  # The file-level checks, which need no database: mode, size, encoding,
  # headers and row count. Raises Refused. The import controller runs this
  # before taking the organization's lock.
  def parse!
    refuse!("import_mode_invalid", "import_mode must be one of #{MODES.join(', ')}") unless MODES.include?(mode)
    if organization.demo? && mode == LIVE_MIGRATION
      refuse!("live_migration_refused_on_demo", "Live migration imports are refused on a demo organization")
    end

    @headers, @records = parse
    if @headers.include?("legacy_source_id") && mode != LIVE_MIGRATION
      code = organization.demo? ? "live_migration_refused_on_demo" : "legacy_source_id_requires_live_migration"
      refuse!(code, "A legacy_source_id column is a live migration import, which needs import_mode live_migration" \
        "#{' and is refused on a demo organization' if organization.demo?}")
    end
    self
  end

  # Validates every parsed row and detects duplicates against the file and
  # the organization's clients. Call it inside the organization's Tax scope,
  # after parse!.
  def check!
    raise ArgumentError, "Call parse! before check!" unless @records

    @rows = @records.each.with_index(2).map { |record, number| build_row(record, number) }
    detect_duplicates
    self
  end

  def summary
    {
      import_mode: mode, total_rows: rows.size, valid_rows: rows.count(&:valid?), invalid_rows: rows.count { |row| !row.valid? },
      rows: rows.map do |row|
        { row_number: row.number, status: row.valid? ? "valid" : "invalid", display_name: row.client.display_name.presence,
          errors: row.errors }.compact
      end
    }
  end

  # Imports the passing rows. Returns the created clients, or nil when rows
  # fail and skip_invalid_rows isn't set. Call it inside a transaction that
  # holds the organization's lock, after check!.
  def execute!(skip_invalid_rows: false)
    return nil if rows.any? { |row| !row.valid? } && !skip_invalid_rows

    rows.select(&:valid?).map do |row|
      row.client.save!
      row.client
    end
  end

  private

  def refuse!(code, message)
    raise Refused.new(code, message)
  end

  # [headers, rows]. Rows are read one at a time and reading stops at the
  # first row past MAX_ROWS, so an oversized file is never fully parsed.
  def parse
    refuse!("csv_missing", "Attach a CSV file as file") unless @upload.respond_to?(:read) && @upload.respond_to?(:size)
    refuse!("csv_too_large", "The CSV file is larger than #{MAX_BYTES / 1.megabyte} MB") if @upload.size > MAX_BYTES

    data = @upload.read(MAX_BYTES + 1).to_s
    refuse!("csv_too_large", "The CSV file is larger than #{MAX_BYTES / 1.megabyte} MB") if data.bytesize > MAX_BYTES
    data = data.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
    unless data.valid_encoding? && !data.include?("\0")
      refuse!("csv_encoding_invalid", "The CSV file must be UTF-8 encoded text")
    end
    refuse!("csv_empty", "The CSV file is empty") if data.strip.empty?

    csv = CSV.new(data, headers: true, header_converters: ->(header) { header.to_s.strip.downcase.gsub(/[\s-]+/, "_") },
      skip_blanks: true)
    first = csv.shift
    headers = csv.headers.is_a?(Array) ? csv.headers : []
    validate_headers!(headers)
    refuse!("csv_no_rows", "The CSV file has no client rows") if first.nil?

    records = [ first ]
    while (record = csv.shift)
      records << record
      refuse!("csv_too_many_rows", "The CSV file has more than #{MAX_ROWS} client rows") if records.size > MAX_ROWS
    end
    [ headers, records ]
  rescue CSV::MalformedCSVError => error
    line = error.message[/line (\d+)/, 1]
    refuse!("csv_malformed", "The CSV file couldn't be read#{" near line #{line}" if line}")
  end

  def validate_headers!(headers)
    headers = headers.compact
    refuse!("csv_headers_missing", "The CSV file needs a header row") if headers.empty?
    unknown = headers - COLUMNS
    refuse!("csv_headers_unknown", "Unknown CSV columns: #{unknown.first(20).join(', ')}") if unknown.any?
    duplicate = headers.select { |header| headers.count(header) > 1 }.uniq
    refuse!("csv_headers_duplicate", "Repeated CSV columns: #{duplicate.join(', ')}") if duplicate.any?
    return if headers.include?("business_name") || (headers.include?("first_name") && headers.include?("last_name"))

    refuse!("csv_headers_missing", "The CSV file needs first_name and last_name columns, or business_name")
  end

  def build_row(record, number)
    errors = []
    attributes = {}
    record.to_h.each do |column, value|
      next if column.nil?

      text = value.to_s.strip
      next if text.empty?

      if BOOLEAN_COLUMNS.include?(column)
        boolean = parse_boolean(text)
        boolean.nil? ? errors << "#{column} must be yes or no" : attributes[column] = boolean
      elsif INTEGER_COLUMNS.include?(column)
        text.match?(/\A\d{1,4}\z/) ? attributes[column] = text.to_i : errors << "#{column} must be a year"
      else
        attributes[column] = text
      end
    end
    attributes["client_type"] = attributes["client_type"]&.downcase ||
      (attributes["business_name"].present? && attributes["first_name"].blank? ? "business" : "individual")
    attributes["filing_status"] = attributes["filing_status"]&.downcase&.gsub(/[\s-]+/, "_")
    attributes["notification_preference"] = attributes["notification_preference"]&.downcase || "email"
    attributes["is_new_client"] = true unless attributes.key?("is_new_client")

    client = TaxClient.new(attributes.compact.merge(organization: organization))
    errors.concat(client.errors.full_messages) unless client.valid?
    Row.new(number: number, attributes: attributes, errors: errors, client: client)
  end

  def parse_boolean(text)
    value = text.downcase
    return true if TRUE_VALUES.include?(value)

    false if FALSE_VALUES.include?(value)
  end

  # Every key a client matches on: its email, its name and its legacy id.
  def duplicate_keys(client_type:, first_name:, last_name:, business_name:, email:, legacy_source_id:)
    name = if client_type == "business"
      [ "business", business_name.to_s.squish.downcase ]
    else
      [ "individual", first_name.to_s.squish.downcase, last_name.to_s.squish.downcase ]
    end
    keys = []
    keys << [ "email", email.to_s.strip.downcase ] if email.present?
    keys << name if name.drop(1).all?(&:present?)
    keys << [ "legacy", legacy_source_id.to_s.strip ] if legacy_source_id.present?
    keys
  end

  def detect_duplicates
    existing = {}
    TaxClient.for_organization(organization).where(system_kind: nil)
      .pluck(:id, :client_type, :first_name, :last_name, :business_name, :email, :legacy_source_id)
      .each do |id, client_type, first_name, last_name, business_name, email, legacy_source_id|
        duplicate_keys(client_type:, first_name:, last_name:, business_name:, email:, legacy_source_id:)
          .each { |key| existing[key] ||= id }
      end

    seen = {}
    rows.each do |row|
      client = row.client
      keys = duplicate_keys(client_type: client.client_type, first_name: client.first_name, last_name: client.last_name,
        business_name: client.business_name, email: client.email, legacy_source_id: client.legacy_source_id)
      keys.each do |key|
        if (existing_id = existing[key])
          row.errors << "Duplicate of existing tax client ##{existing_id} (same #{KEY_LABELS.fetch(key.first)})"
        elsif (first_row = seen[key])
          row.errors << "Duplicate of row #{first_row} in this file (same #{KEY_LABELS.fetch(key.first)})"
        end
      end
      row.errors.uniq!
      keys.each { |key| seen[key] ||= row.number }
    end
  end
end
