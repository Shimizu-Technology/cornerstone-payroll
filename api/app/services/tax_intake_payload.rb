# frozen_string_literal: true

# Normalizes and checks a public personal tax intake questionnaire (#987)
# into the staged submission's payload. Client fields are checked with
# TaxClient's own validations (email, birth dates, routing number checksum,
# direct deposit), so staff review can create the client from them. Errors
# name fields, never their values.
class TaxIntakePayload
  STRING_FIELDS = {
    "first_name" => 100, "last_name" => 100, "email" => 320, "phone" => 200, "mailing_address" => 5_000,
    "spouse_name" => 200, "filing_status" => 60, "notification_preference" => 20, "bank_account_type" => 20,
    "other_income" => 5_000, "changes_from_prior_year" => 5_000, "comments" => 5_000
  }.freeze
  DATE_FIELDS = %w[date_of_birth spouse_dob].freeze
  BOOLEAN_FIELDS = %w[has_prior_year_return has_crypto_transactions wants_direct_deposit].freeze
  BANK_FIELDS = TaxIntakeSubmission::BANK_FIELDS
  REQUIRED_FIELDS = %w[first_name last_name email].freeze
  # The fields a staged submission hands to TaxClient at review.
  CLIENT_FIELDS = (STRING_FIELDS.keys + DATE_FIELDS + BOOLEAN_FIELDS + BANK_FIELDS).freeze
  DEPENDENT_FIELDS = { "name" => 200, "relationship" => 100, "date_of_birth" => 10 }.freeze
  MAX_DEPENDENTS = 10
  TAX_YEARS_BACK = 6
  BOOLEANS = { true => true, false => false, "true" => true, "false" => false }.freeze

  Result = Data.define(:payload, :errors) do
    def valid? = errors.empty?

    def email = payload["email"]
  end

  def self.build(params, organization:, now: Time.current)
    new(params, organization: organization, now: now).build
  end

  def initialize(params, organization:, now:)
    @params = params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h
    @organization = organization
    @now = now
    @errors = []
  end

  def build
    payload = {}
    STRING_FIELDS.each do |field, limit|
      value = @params[field]
      next if value.nil?
      next refuse(field) unless storable_string?(value, limit)

      payload[field] = value.strip.presence
    end
    (DATE_FIELDS + BANK_FIELDS).each do |field|
      value = @params[field]
      next if value.nil?
      next refuse(field) unless storable_string?(value, 40)

      payload[field] = value.strip.presence
    end
    BOOLEAN_FIELDS.each do |field|
      next unless @params.key?(field)
      next refuse(field) unless BOOLEANS.key?(@params[field])

      payload[field] = BOOLEANS.fetch(@params[field])
    end
    REQUIRED_FIELDS.each { |field| refuse(field) if payload[field].blank? }
    refuse("notice_acknowledged") unless BOOLEANS[@params["notice_acknowledged"]] == true
    payload["tax_year"] = tax_year
    payload["dependents"] = dependents
    validate_as_client(payload)

    payload = payload.compact.merge("notice_acknowledged_at" => @now.utc.iso8601)
    Result.new(payload: normalized(payload), errors: @errors.uniq.sort)
  end

  private

  def tax_year
    value = @params["tax_year"]
    latest = @now.year
    return latest - 1 if value.blank?

    year = Integer(value.to_s, 10)
    return year if year.between?(latest - TAX_YEARS_BACK, latest)

    refuse("tax_year")
  rescue ArgumentError
    refuse("tax_year")
  end

  def dependents
    value = @params["dependents"]
    return nil if value.nil?
    return refuse("dependents") unless value.is_a?(Array) && value.size <= MAX_DEPENDENTS

    value.map do |dependent|
      next refuse("dependents") unless dependent.is_a?(Hash)

      DEPENDENT_FIELDS.to_h do |field, limit|
        item = dependent[field]
        refuse("dependents") unless item.nil? || storable_string?(item, limit)
        [ field, item.is_a?(String) ? item.strip.presence : nil ]
      end.compact.presence
    end.compact.presence
  end

  # The fields as TaxClient normalizes them, so the staged payload and the
  # client staff later create agree.
  def validate_as_client(payload)
    @client = TaxClient.new(organization: @organization, client_type: "individual", **client_attributes(payload))
    return if @client.valid?

    fields = @client.errors.attribute_names.map(&:to_s) & CLIENT_FIELDS
    fields.each { |field| refuse(field) }
    # An invalid client with no field we can name still refuses the submission.
    refuse("submission") if fields.empty?
  end

  def normalized(payload)
    CLIENT_FIELDS.each do |field|
      next unless payload.key?(field)

      payload[field] = @client.public_send(field)
    end
    payload.compact
  end

  def client_attributes(payload)
    payload.slice(*CLIENT_FIELDS).symbolize_keys
  end

  # A string within its limit that PostgreSQL can store: a NUL byte would pass
  # the encrypted staged payload and only fail when review creates the client.
  def storable_string?(value, limit)
    value.is_a?(String) && value.length <= limit && !value.include?("\u0000")
  end

  def refuse(field)
    @errors << field
    nil
  end
end
