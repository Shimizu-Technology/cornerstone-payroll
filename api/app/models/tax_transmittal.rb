# frozen_string_literal: true

# A numbered Tax document transmittal (#978): the list of documents a firm
# hands a tax client, linked to the client and optionally one of the client's
# returns. Numbers read PREFIX-YYYY-NNNN (TR-2026-0001 by default; the prefix
# comes from TaxPracticeSetting) and are unique per organization.
#
# Status only moves forward: draft, then sent, then acknowledged. Only a draft
# can be edited or deleted. The database enforces the same lifecycle
# (TaxTransmittalGuards) and ties an optional return to the same client.
class TaxTransmittal < ApplicationRecord
  include TaxPracticeRecord

  class NumberingFailed < StandardError; end

  STATUSES = %w[draft sent acknowledged].freeze
  TRANSITIONS = { "draft" => %w[sent], "sent" => %w[acknowledged], "acknowledged" => [] }.freeze
  ITEM_KINDS = %w[document tax_form check payment other].freeze
  ITEM_KEYS = %w[kind title description quantity amount_cents].freeze
  ITEM_GROUPS = {
    "document" => "Documents", "tax_form" => "Tax forms", "check" => "Checks", "payment" => "Payments",
    "other" => "Additional items"
  }.freeze
  MAX_ITEMS = 50
  # The tax_transmittals_items_check limit on octet_length(items::text).
  MAX_ITEMS_BYTES = 100_000
  MAX_CENTS = 99_999_999_999
  NUMBER_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,39}\z/
  EMAIL_FORMAT = TaxPracticeSetting::EMAIL_FORMAT
  CONTENT_FIELDS = %w[items tax_return_id recipient_name recipient_email notes transmittal_date].freeze

  belongs_to :tax_client
  belongs_to :tax_return, optional: true
  belongs_to :created_by, class_name: "User", optional: true
  has_many :notifications, class_name: "TaxPracticeNotification", dependent: :restrict_with_error

  attr_readonly :tax_client_id, :transmittal_number, :sequence_year, :sequence_number, :legacy_source_id

  before_validation :normalize_fields

  validates :transmittal_number, presence: true, format: { with: NUMBER_FORMAT }
  validates :status, inclusion: { in: STATUSES }
  validates :transmittal_date, presence: true
  validates :notes, length: { maximum: 5_000 }
  validates :recipient_name, length: { maximum: 200 }
  validates :recipient_email, length: { maximum: 320 }, format: { with: EMAIL_FORMAT }, allow_nil: true
  validate { parent_in_same_organization(:tax_client) }
  validate :return_belongs_to_client
  validate :items_valid
  validate :status_moves_forward, if: :will_save_change_to_status?
  validate :contents_frozen_once_sent, on: :update
  validate :items_present_to_send, if: -> { will_save_change_to_status? && status == "sent" }

  scope :ordered, -> { order(created_at: :desc, id: :desc) }

  def self.search(query)
    term = query.to_s.strip.first(100)
    return all if term.empty?

    like = "%#{sanitize_sql_like(term)}%"
    joins(:tax_client).where(<<~SQL.squish, like: like)
      tax_transmittals.transmittal_number ILIKE :like OR tax_clients.first_name ILIKE :like
      OR tax_clients.last_name ILIKE :like OR tax_clients.business_name ILIKE :like
      OR concat_ws(' ', tax_clients.first_name, tax_clients.last_name) ILIKE :like
    SQL
  end

  # Numbers and saves a new transmittal. The organization's settings row is
  # locked FOR UPDATE for the rest of the transaction, so concurrent creates
  # take turns and never pick the same number; a number taken some other way
  # (a legacy import) is skipped, never reused.
  def self.create_numbered!(attributes, organization:, today: PayrollBusinessClock.today)
    transaction do
      settings = TaxPracticeSetting.lock_for!(organization)
      year = today.year
      prefix = settings.transmittal_prefix
      sequence = settings.next_transmittal_sequence!(year, highest_sequence(organization, prefix, year))
      transmittal = new(attributes.merge(organization_id: organization.id, sequence_year: year, sequence_number: sequence,
        transmittal_number: format("%<prefix>s-%<year>d-%<sequence>04d", prefix: prefix, year: year, sequence: sequence)))
      transmittal.transmittal_date ||= today
      transmittal.save!
      settings.save!
      transmittal
    end
  end

  # The highest sequence already used for the year: stored sequences, and
  # numbers in PREFIX-YYYY-NNNN form (legacy imports keep their number but
  # may have no sequence).
  def self.highest_sequence(organization, prefix, year)
    pattern = "^#{Regexp.escape(prefix)}-#{year}-([0-9]{1,6})$"
    scope = for_organization(organization)
    stored = scope.where(sequence_year: year).maximum(:sequence_number).to_i
    parsed = scope.where("transmittal_number ~ ?", pattern)
      .pick(Arel.sql(sanitize_sql_array([ "max(substring(transmittal_number from ?)::integer)", pattern ])))
    [ stored, parsed.to_i ].max
  end

  def draft?
    status == "draft"
  end

  def editable?
    draft?
  end

  def items_total_cents
    Array(items).sum { |item| item.is_a?(Hash) && item["amount_cents"].is_a?(Integer) ? item["amount_cents"] : 0 }
  end

  # Moves to sent or acknowledged, stamping the time.
  def advance_to(next_status, at: Time.current)
    self.status = next_status
    self.sent_at ||= at if %w[sent acknowledged].include?(next_status)
    self.acknowledged_at ||= at if next_status == "acknowledged"
  end

  private

  def normalize_fields
    self.recipient_name = recipient_name.to_s.squish.presence
    self.recipient_email = recipient_email.to_s.strip.downcase.presence
    self.notes = notes.to_s.strip.presence
    self.items = normalized_items
  end

  def normalized_items
    list = items
    list = JSON.parse(list) if list.is_a?(String)
    return list unless list.is_a?(Array)

    list.map do |item|
      next item unless item.respond_to?(:to_h) && !item.is_a?(Array)

      item = item.to_h.stringify_keys
      normalized = {
        "kind" => item["kind"].to_s.strip.presence || "document",
        "title" => item["title"].to_s.squish.presence,
        "description" => item["description"].to_s.strip.presence,
        "quantity" => whole_number(item["quantity"]),
        "amount_cents" => whole_number(item["amount_cents"])
      }.compact
      normalized.merge(item.except(*ITEM_KEYS))
    end
  rescue JSON::ParserError
    list
  end

  def whole_number(value)
    return value unless value.is_a?(String)

    value.strip.match?(/\A\d+\z/) ? Integer(value.strip, 10) : value.presence
  end

  def items_valid
    return errors.add(:items, "must be a list") unless items.is_a?(Array)

    errors.add(:items, "can have at most #{MAX_ITEMS} items") if items.size > MAX_ITEMS
    if TaxPracticeRecord.jsonb_text_bytesize(items) > MAX_ITEMS_BYTES
      errors.add(:items, "are too large (at most #{MAX_ITEMS_BYTES / 1_000} KB in total)")
    end
    items.each_with_index do |item, index|
      label = "item #{index + 1}"
      next errors.add(:items, "#{label} must be an object") unless item.is_a?(Hash)

      errors.add(:items, "#{label} has unknown fields") if (item.keys - ITEM_KEYS).any?
      errors.add(:items, "#{label} needs a known kind") unless ITEM_KINDS.include?(item["kind"])
      unless item["title"].is_a?(String) && item["title"].length.between?(1, 200)
        errors.add(:items, "#{label} needs a title of at most 200 characters")
      end
      if item.key?("description") && !(item["description"].is_a?(String) && item["description"].length <= 1_000)
        errors.add(:items, "#{label} description must be text of at most 1000 characters")
      end
      if item.key?("quantity") && !(item["quantity"].is_a?(Integer) && item["quantity"].between?(1, 9_999))
        errors.add(:items, "#{label} quantity must be a whole number from 1 to 9999")
      end
      if item.key?("amount_cents") && !(item["amount_cents"].is_a?(Integer) && item["amount_cents"].between?(0, MAX_CENTS))
        errors.add(:items, "#{label} needs amount_cents as whole cents from 0")
      end
    end
  end

  # The composite foreign key refuses another client's return in SQL; a
  # return outside the organization is invisible here and reads as missing.
  def return_belongs_to_client
    return if tax_return_id.blank?

    if tax_return.nil?
      errors.add(:tax_return_id, "must be a return in this organization")
    elsif tax_return.tax_client_id != tax_client_id || tax_return.organization_id != organization_id
      errors.add(:tax_return_id, "must be one of this client's returns")
    end
  end

  def status_moves_forward
    previous = status_in_database
    return if previous.nil? || !STATUSES.include?(status)
    return if TRANSITIONS.fetch(previous, []).include?(status)

    errors.add(:status, "can't move from #{previous} to #{status}")
  end

  def contents_frozen_once_sent
    return if status_in_database == "draft"

    changed = CONTENT_FIELDS.select { |field| will_save_change_to_attribute?(field) }
    errors.add(:base, "A sent transmittal can't be edited") if changed.any?
  end

  def items_present_to_send
    errors.add(:items, "must list at least one item before the transmittal is sent") if Array(items).empty?
  end
end
