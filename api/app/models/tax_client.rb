# frozen_string_literal: true

# A Tax Practice client, an individual or a business (#971). Date of birth,
# spouse date of birth and the refund direct-deposit bank fields are Active
# Record encrypted; staff API responses mask them (TaxClientPayload) and an
# explicit reveal is audited. The organization's one internal firm client
# (system_kind "internal") holds the firm's own work and can't be archived
# or deleted.
class TaxClient < ApplicationRecord
  include TaxPracticeRecord

  CLIENT_TYPES = %w[individual business].freeze
  FILING_STATUSES = %w[
    single married_filing_jointly married_filing_separately head_of_household qualifying_surviving_spouse
  ].freeze
  NOTIFICATION_PREFERENCES = %w[email none].freeze
  BANK_ACCOUNT_TYPES = %w[checking savings].freeze
  SYSTEM_KINDS = %w[internal].freeze
  SENSITIVE_FIELDS = %w[date_of_birth spouse_dob bank_routing_number bank_account_number].freeze
  DATE_FIELDS = %w[date_of_birth spouse_dob].freeze
  INTERNAL_PROTECTED_FIELDS = %w[client_type first_name last_name business_name].freeze
  INTERNAL_ATTRIBUTES = {
    client_type: "business", business_name: "Internal firm work", has_tax_returns: false, is_new_client: false,
    notification_preference: "none", system_kind: "internal"
  }.freeze

  encrypts :date_of_birth, :spouse_dob, :bank_routing_number, :bank_account_number

  belongs_to :linked_company, class_name: "Company", optional: true
  belongs_to :archived_by, class_name: "User", optional: true
  has_many :contacts, class_name: "TaxClientContact", dependent: :restrict_with_error
  has_many :dependents, class_name: "TaxDependent", dependent: :restrict_with_error
  has_many :client_service_types, class_name: "TaxClientServiceType", dependent: :restrict_with_error
  has_many :consents, class_name: "TaxReturnConsent", dependent: :restrict_with_error
  has_many :account_links, class_name: "TaxClientAccountLink", dependent: :restrict_with_error
  has_many :service_types, through: :client_service_types, source: :practice_service_type

  attr_readonly :system_kind

  before_validation :normalize_fields

  validates :client_type, inclusion: { in: CLIENT_TYPES }
  validates :first_name, :last_name, presence: true, if: :individual?
  validates :business_name, presence: true, if: :business?
  validates :first_name, :last_name, length: { maximum: 100 }
  validates :business_name, length: { maximum: 200 }
  validates :spouse_name, :phone, length: { maximum: 200 }
  validates :email, length: { maximum: 320 }, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_nil: true
  validates :mailing_address, :changes_from_prior_year, :other_income, :comments, length: { maximum: 5_000 }
  validates :filing_status, inclusion: { in: FILING_STATUSES }, allow_nil: true
  validates :notification_preference, inclusion: { in: NOTIFICATION_PREFERENCES }
  validates :bank_account_type, inclusion: { in: BANK_ACCOUNT_TYPES }, allow_nil: true
  validates :system_kind, inclusion: { in: SYSTEM_KINDS }, allow_nil: true
  validates :denied_eic_actc_year, numericality: { only_integer: true, in: 1990..2100 }, allow_nil: true
  validates :legacy_source_id, length: { maximum: 200 }
  validate { DATE_FIELDS.each { |field| birth_date_valid(field) } }
  validate :bank_details_are_valid
  validate :internal_client_stays_active
  validate :payroll_link_is_business

  scope :active, -> { where(archived_at: nil) }
  scope :archived, -> { where.not(archived_at: nil) }
  scope :ordered, lambda {
    order(Arel.sql("CASE WHEN tax_clients.system_kind IS NOT NULL THEN 0 ELSE 1 END, " \
      "lower(coalesce(tax_clients.business_name, tax_clients.last_name)), lower(coalesce(tax_clients.first_name, '')), tax_clients.id"))
  }

  def self.search(query)
    term = query.to_s.strip.first(100)
    return all if term.empty?

    like = "%#{sanitize_sql_like(term)}%"
    where("tax_clients.email ILIKE :like OR tax_clients.phone ILIKE :like", like: like)
      .or(matching_name_or_phone(term))
  end

  # Shared by client and return search. Bind every word and match it against the
  # same client, so a name can be entered in either order.
  def self.matching_name_or_phone(term)
    words = term.tr(",", " ").split.presence || [ term ]
    words = words.map { |word| "%#{sanitize_sql_like(word)}%" }
    names = words.reduce(all) do |scope, word|
      scope.where(<<~SQL.squish, word: word)
        tax_clients.first_name ILIKE :word OR tax_clients.last_name ILIKE :word OR tax_clients.business_name ILIKE :word
      SQL
    end
    return names unless term.match?(/\A[+()\d.\s-]+\z/)

    digits = term.gsub(/\D/, "")
    return names if digits.empty?

    names.or(where("regexp_replace(tax_clients.phone, '[^0-9]', '', 'g') LIKE ?", "%#{digits}%"))
  end

  # Clients who may be the person or business being added: the same full name
  # or business name in any case, or the same phone number however it was
  # typed. A number saved without an area code matches on its last 7 digits.
  def self.possible_matches(candidate)
    found = none
    if candidate.first_name.present? && candidate.last_name.present?
      found = found.or(where("lower(tax_clients.first_name) = lower(?) AND lower(tax_clients.last_name) = lower(?)",
        candidate.first_name, candidate.last_name))
    end
    if candidate.business_name.present?
      found = found.or(where("lower(tax_clients.business_name) = lower(?)", candidate.business_name))
    end
    digits = candidate.phone.to_s.gsub(/\D/, "")
    if digits.length >= 7
      saved = "regexp_replace(tax_clients.phone, '[^0-9]', '', 'g')"
      found = found.or(where("right(#{saved}, 7) = ? AND (length(#{saved}) < 10 OR ? < 10 OR right(#{saved}, 10) = ?)",
        digits.last(7), digits.length, digits.last(10)))
    end
    where(system_kind: nil).merge(found)
  end

  # The organization's internal firm client and whether this call created
  # it. Call it inside the organization's Tax staff scope. The savepoint keeps
  # a lost race on idx_tax_clients_one_internal_per_organization from aborting
  # the caller's transaction; the loser gets the winner's client, not created.
  def self.find_or_create_internal(organization)
    existing = for_organization(organization).find_by(system_kind: "internal")
    return [ existing, false ] if existing

    [ transaction(requires_new: true) { create!(organization: organization, **INTERNAL_ATTRIBUTES) }, true ]
  rescue ActiveRecord::RecordNotUnique
    [ for_organization(organization).find_by!(system_kind: "internal"), false ]
  end

  def self.ensure_internal!(organization)
    find_or_create_internal(organization).first
  end

  def individual?
    client_type == "individual"
  end

  def business?
    client_type == "business"
  end

  def internal?
    system_kind == "internal"
  end

  def archived?
    archived_at.present?
  end

  def display_name
    return business_name if business? && business_name.present?

    [ last_name, first_name ].compact_blank.join(", ")
  end

  # The name the way staff say it: "Mina Toves".
  def spoken_name
    individual? ? [ first_name, last_name ].compact_blank.join(" ") : display_name
  end

  # The internal firm client fails validation (and the database check).
  def archive!(actor)
    update!(archived_at: Time.current, archived_by: actor) unless archived?
  end

  def unarchive!
    update!(archived_at: nil, archived_by: nil) if archived?
  end

  private

  def normalize_fields
    %i[first_name last_name business_name spouse_name phone legacy_source_id].each do |field|
      self[field] = self[field].to_s.strip.presence
    end
    self.email = email.to_s.strip.downcase.presence
    %i[mailing_address changes_from_prior_year other_income comments filing_status bank_account_type].each do |field|
      self[field] = self[field].is_a?(String) ? self[field].strip.presence : self[field]
    end
    DATE_FIELDS.each { |field| self[field] = normalized_birth_date(self[field]) }
    self.bank_routing_number = digits_or_original(bank_routing_number)
    self.bank_account_number = digits_or_original(bank_account_number)
  end

  def digits_or_original(value)
    text = value.to_s.strip
    return nil if text.empty?

    text.match?(/\A[\d\s-]+\z/) ? text.delete("^0-9") : text
  end

  # A live organization needs a real routing number (it passes the ABA
  # checksum); a demo organization only fictional ones, like demo payroll.
  def bank_details_are_valid
    if bank_routing_number.present?
      if !bank_routing_number.match?(/\A\d{9}\z/)
        errors.add(:bank_routing_number, "must be 9 digits")
      elsif organization&.demo?
        errors.add(:bank_routing_number, "must be fictional in a demo organization") if AbaRoutingNumber.valid_checksum?(bank_routing_number)
      elsif !AbaRoutingNumber.valid_checksum?(bank_routing_number)
        errors.add(:bank_routing_number, "isn't a valid routing number")
      end
    end
    if bank_account_number.present? && !bank_account_number.match?(/\A\d{4,17}\z/)
      errors.add(:bank_account_number, "must be 4 to 17 digits")
    end
    return unless wants_direct_deposit

    errors.add(:bank_routing_number, "is required for direct deposit") if bank_routing_number.blank?
    errors.add(:bank_account_number, "is required for direct deposit") if bank_account_number.blank?
    errors.add(:bank_account_type, "is required for direct deposit") if bank_account_type.blank?
  end

  # Only a business client links to a Payroll company, under an active §7216
  # payroll_entity_link consent (require_tax_consent_for_payroll_link).
  def payroll_link_is_business
    errors.add(:client_type, "must be business while linked to a Payroll company") if linked_company_id && !business?
  end

  def internal_client_stays_active
    return unless internal?

    errors.add(:base, "The internal firm client can't be archived") if archived_at.present?
    return unless persisted? && INTERNAL_PROTECTED_FIELDS.any? { |field| will_save_change_to_attribute?(field) }

    errors.add(:base, "The internal firm client's name and type can't change")
  end
end
