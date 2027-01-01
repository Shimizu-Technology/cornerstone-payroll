# frozen_string_literal: true

# A Tax return or Notice Response for a tax client (#972), unique per client,
# tax year, return type and form type within the organization.
#
# Signature before filing: a return can't enter a stage flagged
# requires_signature_before_entry, lose its signature while in one, or carry
# a filed status or filed_at, unless signature_status is signed or waived.
# The check reads the stage's flag, never its slug, and the database
# enforces the same rule (TaxReturnWorkflowGuards and the
# tax_returns_signature_before_filing check).
#
# Fees, discounts, payments and outcomes are whole cents. payment_status is
# derived from the amounts unless the fee is waived.
class TaxReturn < ApplicationRecord
  include TaxPracticeRecord

  RETURN_TYPES = %w[individual business amended prior_year extension notice other].freeze
  JURISDICTIONS = %w[guam federal both other].freeze
  SOURCES = %w[admin_created public_intake spreadsheet_import portal legacy_import].freeze
  PRIORITIES = %w[normal high urgent].freeze
  FILED_STATUSES = TaxReturnReviewGuards::FILED_STATUSES
  FILING_STATUSES = (%w[not_filed ready_to_file] + FILED_STATUSES).freeze
  SIGNATURE_STATUSES = %w[not_needed requested signed waived].freeze
  SIGNATURE_COMPLETE_STATUSES = %w[signed waived].freeze
  TAX_OUTCOME_STATUSES = %w[unknown refund tax_due no_balance].freeze
  TAX_OUTCOMES_WITH_AMOUNT = %w[refund tax_due].freeze
  PAYMENT_STATUSES = %w[unpaid partially_paid paid waived].freeze
  NOTICE_CATEGORIES = %w[income_tax guam_grt other].freeze
  NOTICE_FIELDS = %w[notice_category notice_number notice_received_on payroll_notice_reference].freeze
  MAX_CENTS = 99_999_999_999
  MAX_FEE_LINES = 50
  SIGNATURE_REQUIRED = :signature_required
  REVIEWED_FIELDS = %w[tax_year form_type return_type jurisdiction tax_outcome_status tax_outcome_amount_cents].freeze
  REVIEW_REQUIRED = :tax_review_required
  REVIEW_EDIT_BLOCKED = :tax_review_edit_blocked
  REVIEW_MESSAGES = {
    REVIEW_REQUIRED => "A reviewer needs to approve this first.",
    REVIEW_EDIT_BLOCKED => "Send it back first, then change it."
  }.freeze
  # Shown on every Notice Response so a notice is logged once, in the right
  # module. A combined letter is cross-referenced by text, never linked to a
  # Payroll record.
  NOTICE_ROUTING = {
    handled_in_tax_practice: %w[income_tax guam_grt],
    payroll_agency_notice_forms: %w[941 W-1 SSA W-2],
    payroll_destination: "Payroll Agency Notices",
    message: "Employer payroll notices (941, W-1, SSA, W-2) belong in Payroll Agency Notices. Income-tax and Guam GRT " \
             "notices stay here in Tax Practice. For a letter that covers both, log the payroll part in Payroll Agency " \
             "Notices and enter its reference in payroll_notice_reference.",
    cross_reference_fields: %w[payroll_notice_reference related_tax_return_id]
  }.freeze

  belongs_to :tax_client
  belongs_to :stage, class_name: "TaxWorkflowStage", foreign_key: :tax_workflow_stage_id, optional: true,
    inverse_of: :tax_returns
  belongs_to :assigned_to, class_name: "User", optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true
  belongs_to :review_approval_event, class_name: "TaxReturnWorkflowEvent", optional: true
  belongs_to :related_tax_return, class_name: "TaxReturn", optional: true
  # The optional Invoice Center invoice (#976), set and cleared only by
  # TaxReturnInvoiceLinksController; require_tax_practice_linked_invoice keeps
  # it a Tax Practice invoice of this organization.
  belongs_to :linked_invoice, class_name: "Invoice", optional: true
  has_many :income_sources, class_name: "TaxReturnIncomeSource", dependent: :restrict_with_error
  has_many :workflow_events, class_name: "TaxReturnWorkflowEvent", dependent: :restrict_with_error
  has_many :documents, class_name: "TaxReturnDocument", dependent: :restrict_with_error
  # Payments recorded on the return itself; TaxReturns::PaymentLedger writes them.
  has_many :payments, class_name: "TaxReturnPayment", dependent: :restrict_with_error
  has_many :document_requests, class_name: "TaxDocumentRequest", dependent: :restrict_with_error

  attr_readonly :tax_client_id, :legacy_source_id

  before_validation :normalize_fields
  before_validation :apply_stage_entry
  before_validation :apply_status_timestamps
  before_validation :clear_review_if_invalidated

  validates :tax_year, numericality: { only_integer: true, in: 1990..2100 }
  validates :return_type, inclusion: { in: RETURN_TYPES }
  validates :form_type, presence: true, length: { maximum: 60 }
  validates :tax_year, uniqueness: { scope: %i[organization_id tax_client_id return_type form_type],
    message: "already has a return of this type and form for the client" }
  validates :jurisdiction, inclusion: { in: JURISDICTIONS }
  validates :source, inclusion: { in: SOURCES }
  validates :priority, inclusion: { in: PRIORITIES }
  validates :filing_status, inclusion: { in: FILING_STATUSES }
  validates :signature_status, inclusion: { in: SIGNATURE_STATUSES }
  validates :tax_outcome_status, inclusion: { in: TAX_OUTCOME_STATUSES }
  validates :payment_status, inclusion: { in: PAYMENT_STATUSES }
  validates :letter_subject, length: { in: 1..200 }, allow_nil: true
  validates :letter_agency, inclusion: { in: TaxReturns::LetterDetails::AGENCIES.keys }, allow_nil: true
  validates :notice_category, inclusion: { in: NOTICE_CATEGORIES }, allow_nil: true
  validates :tax_outcome_amount_cents, :base_fee_cents, :discount_amount_cents, :amount_paid_cents,
    numericality: { only_integer: true, in: 0..MAX_CENTS }
  validates :drt_confirmation, :irs_confirmation, :notice_number, length: { maximum: 100 }
  validates :payroll_notice_reference, length: { maximum: 200 }
  validates :discount_reason, length: { maximum: 500 }
  validates :tax_outcome_notes, :payment_notes, length: { maximum: 2_000 }
  validates :notes, length: { maximum: 10_000 }
  validates :discount_reason, presence: { message: "is required when a discount is given" },
    if: -> { discount_amount_cents.to_i.positive? }
  validate { parent_in_same_organization(:tax_client) }
  validate { parent_in_same_organization(:stage) }
  validate { parent_in_same_organization(:related_tax_return) }
  validate :references_exist
  validate :stage_assignable, if: :will_save_change_to_tax_workflow_stage_id?
  validate :signature_complete_before_entry_or_filing
  validate :review_complete_before_entry_or_filing
  validate :staff_hold_tax_grants
  validate :fee_line_items_valid
  validate :discount_within_fee
  validate :letter_dates_in_range
  validate :notice_fields_only_on_notices
  validate :related_return_is_another

  scope :ordered, -> { order(tax_year: :desc, id: :desc) }
  attr_accessor :suppress_stage_signature_request

  def self.search(query)
    term = query.to_s.strip.first(100)
    return all if term.empty?

    like = "%#{sanitize_sql_like(term)}%"
    scope = joins(:tax_client)
    matching = scope.where(<<~SQL.squish, like: like)
      tax_returns.notice_number ILIKE :like OR (
        CASE WHEN tax_returns.return_type = 'notice' THEN #{LETTER_SUBJECT_SQL}
        ELSE tax_returns.form_type END
      ) ILIKE :like
    SQL
    matching.or(scope.merge(TaxClient.matching_name_or_phone(term)))
  end

  LETTER_SUBJECT_SQL = <<~SQL.squish.freeze
    COALESCE(tax_returns.letter_subject, NULLIF(regexp_replace(tax_returns.form_type, ' · [0-9a-f]{32}$', ''), 'general'), 'Letter to read')
  SQL

  def display_form_type
    return form_type unless notice?

    letter_subject || form_type&.sub(/ · [0-9a-f]{32}\z/, "")&.then { |name| name unless name == "general" } || "Letter to read"
  end

  def display_agency
    TaxReturns::LetterDetails::LABELS[letter_agency] if notice?
  end

  def notice?
    return_type == "notice"
  end

  def signature_complete?
    SIGNATURE_COMPLETE_STATUSES.include?(signature_status)
  end

  def filed?
    FILED_STATUSES.include?(filing_status) || filed_at.present?
  end

  # Whether it still has to be filed. A rejected filing has to be filed again.
  # STILL_TO_FILE_SQL is the same rule for a whole list.
  def still_to_file?
    filing_status == "rejected" || !filed?
  end

  STILL_TO_FILE_SQL = <<~SQL.squish.freeze
    (tax_returns.filing_status = 'rejected'
      OR (tax_returns.filed_at IS NULL AND tax_returns.filing_status NOT IN (#{TaxReturnReviewGuards.filed_statuses_sql})))
  SQL

  # The one meaning of "late" (TaxReturnListQuery#condition is its SQL): open,
  # still to be filed, and due before today in Guam.
  def late?(today = TaxReturnListQuery.guam_today)
    due_on.present? && due_on < today && !stage&.is_terminal && still_to_file?
  end

  def signature_refused?
    errors.of_kind?(:signature_status, SIGNATURE_REQUIRED)
  end

  def review_refusal
    REVIEW_MESSAGES.keys.find { |code| errors.of_kind?(:base, code) }
  end

  def tax_review_version
    updated_at.utc.iso8601(6)
  end

  def own_work_for_review?(user)
    preparers = (review_preparer_ids + [ assigned_to_id ]).compact
    preparers.empty? || preparers.include?(user.id)
  end

  def fee_line_items_total_cents
    # Only whole-cent amounts count; fee_line_items_valid refuses the rest.
    Array(fee_line_items).sum { |item| item.is_a?(Hash) && item["amount_cents"].is_a?(Integer) ? item["amount_cents"] : 0 }
  end

  def gross_fee_cents
    base_fee_cents.to_i + fee_line_items_total_cents
  end

  def final_fee_cents
    [ gross_fee_cents - discount_amount_cents.to_i, 0 ].max
  end

  def balance_due_cents
    return 0 if payment_status == "waived"

    [ final_fee_cents - amount_paid_cents.to_i, 0 ].max
  end

  def credit_cents
    [ amount_paid_cents.to_i - final_fee_cents, 0 ].max
  end

  private

  def normalize_fields
    if !notice? && return_type_in_database == "notice"
      self.letter_subject = self.letter_printed_on = self.letter_agency = nil
      self.form_type = form_type&.sub(/ · [0-9a-f]{32}\z/, "")
    end
    self.letter_subject = letter_subject.squish if will_save_change_to_letter_subject? && letter_subject
    # Keep imported form names intact when staff change other fields.
    if new_record? || will_save_change_to_form_type?
      self.form_type = form_type.to_s.squish.presence || "general"
    end
    %i[drt_confirmation irs_confirmation notice_number payroll_notice_reference].each do |field|
      self[field] = self[field].to_s.squish.presence
    end
    %i[discount_reason tax_outcome_notes payment_notes notes].each do |field|
      self[field] = self[field].to_s.strip.presence
    end
    self.tax_outcome_amount_cents = 0 unless TAX_OUTCOMES_WITH_AMOUNT.include?(tax_outcome_status)
    self.fee_line_items = normalized_fee_line_items
    self.received_at ||= Time.current
    derive_payment_status
  end

  # Unless the fee is waived, the status follows the amounts. An unknown
  # status is left for the inclusion validation to refuse, so it never
  # silently replaces (or un-waives) the stored one.
  def derive_payment_status
    return unless payment_status.nil? || PAYMENT_STATUSES.include?(payment_status)

    unless payment_status == "waived"
      self.payment_status = if amount_paid_cents.to_i.zero? then "unpaid"
      elsif amount_paid_cents.to_i < final_fee_cents then "partially_paid"
      else "paid"
      end
    end
    self.paid_at = payment_status == "paid" ? (paid_at || Time.current) : nil
  end

  # Entering a stage requests a signature if the stage asks for one (unless
  # it is already signed, waived or requested) and completes the return in a
  # terminal stage.
  def apply_stage_entry
    return unless will_save_change_to_tax_workflow_stage_id?

    if stage&.requests_signature_on_entry && signature_status == "not_needed" && !suppress_stage_signature_request
      self.signature_status = "requested"
    end
    # Empty until the first move: what came in since counts (TaxReturns::DocumentsIn).
    self.stage_changed_at = Time.current if persisted?
    self.completed_at = stage&.is_terminal ? (completed_at || Time.current) : nil
  end

  def apply_status_timestamps
    self.signature_requested_at ||= Time.current if signature_status == "requested"
    self.signed_at = signature_status == "signed" ? (signed_at || Time.current) : nil
    self.filed_at ||= Time.current if FILED_STATUSES.include?(filing_status)
  end

  # A stage or related return in another organization is invisible here, so
  # it reads as missing (the composite foreign keys refuse it in SQL too).
  def references_exist
    errors.add(:tax_workflow_stage_id, "must be a stage in this organization") if tax_workflow_stage_id.present? && stage.nil?
    return unless related_tax_return_id.present? && related_tax_return.nil?

    errors.add(:related_tax_return_id, "must be a return in this organization")
  end

  def stage_assignable
    return if stage.nil?

    errors.add(:tax_workflow_stage_id, "must be an active stage") unless stage.is_active
  end

  def signature_complete_before_entry_or_filing
    return if signature_complete?

    if filed?
      errors.add(:signature_status, SIGNATURE_REQUIRED, message: "must be signed or waived before the return is filed")
    elsif stage&.requires_signature_before_entry &&
        (new_record? || will_save_change_to_tax_workflow_stage_id? || will_save_change_to_signature_status?)
      errors.add(:signature_status, SIGNATURE_REQUIRED, message: "must be signed or waived before the return enters this stage")
    end
  end

  def reviewed_fields_changed?
    persisted? && REVIEWED_FIELDS.any? { |field| will_save_change_to_attribute?(field) }
  end

  def clear_review_if_invalidated
    returning_to_unflagged_stage = persisted? && will_save_change_to_tax_workflow_stage_id? && !stage&.requires_review_before_entry
    return unless reviewed_fields_changed? || returning_to_unflagged_stage

    self.review_approval_event = nil
    self.review_rule_exempt = false
  end

  def review_complete_before_entry_or_filing
    if reviewed_fields_changed? && stage&.requires_review_before_entry && !(notice? && return_type_in_database == "notice")
      errors.add(:base, REVIEW_EDIT_BLOCKED, message: REVIEW_MESSAGES.fetch(REVIEW_EDIT_BLOCKED))
    elsif !notice? && !review_rule_exempt && !review_approval_event_id && (filed? || stage&.requires_review_before_entry)
      errors.add(:base, REVIEW_REQUIRED, message: REVIEW_MESSAGES.fetch(REVIEW_REQUIRED))
    end
  end

  # An assignee or reviewer must be Tax staff of this organization (the
  # composite foreign key keeps them in it).
  def staff_hold_tax_grants
    { assigned_to_id: :assigned_to, reviewed_by_id: :reviewed_by }.each do |column, association|
      next unless will_save_change_to_attribute?(column) && self[column].present?
      next if TaxStaffAccessGrant.lookup_active(user_id: self[column], organization_id: organization_id)

      errors.add(association, "must hold an active Tax staff grant in this organization")
    end
  end

  def normalized_fee_line_items
    items = fee_line_items
    items = JSON.parse(items) if items.is_a?(String)
    return items unless items.is_a?(Array)

    items.map do |item|
      next item unless item.respond_to?(:to_h)

      item = item.to_h.stringify_keys
      amount = item["amount_cents"]
      amount = Integer(amount, 10) if amount.is_a?(String) && amount.strip.match?(/\A\d+\z/)
      { "label" => item["label"].to_s.squish.presence, "amount_cents" => amount,
        "notes" => item["notes"].to_s.strip.presence }.compact.merge(item.except("label", "amount_cents", "notes"))
    end
  rescue JSON::ParserError
    items
  end

  def fee_line_items_valid
    unless fee_line_items.is_a?(Array)
      return errors.add(:fee_line_items, "must be a list")
    end
    errors.add(:fee_line_items, "can have at most #{MAX_FEE_LINES} lines") if fee_line_items.size > MAX_FEE_LINES
    fee_line_items.each_with_index do |item, index|
      line = "line #{index + 1}"
      next errors.add(:fee_line_items, "#{line} must be an object") unless item.is_a?(Hash)

      errors.add(:fee_line_items, "#{line} has unknown fields") if (item.keys - %w[label amount_cents notes]).any?
      errors.add(:fee_line_items, "#{line} needs a label of at most 120 characters") unless item["label"].is_a?(String) &&
        item["label"].length.between?(1, 120)
      unless item["amount_cents"].is_a?(Integer) && item["amount_cents"].between?(0, MAX_CENTS)
        errors.add(:fee_line_items, "#{line} needs amount_cents as whole cents from 0")
      end
      errors.add(:fee_line_items, "#{line} notes are too long") if item["notes"].to_s.length > 500
    end
  end

  def discount_within_fee
    return unless discount_amount_cents.to_i > gross_fee_cents

    errors.add(:discount_amount_cents, "can't be more than the base fee plus fee lines")
  end

  def letter_dates_in_range
    %i[due_on notice_received_on letter_printed_on].each do |field|
      raw = read_attribute_before_type_cast(field)
      next if raw.blank? || (!will_save_change_to_attribute?(field) && self[field].present?)

      errors.add(field, TaxReturns::LetterDetails::DATE_MESSAGE) unless TaxReturns::LetterDetails.date?(raw)
    end
  end

  def notice_fields_only_on_notices
    return if notice?

    NOTICE_FIELDS.each { |field| errors.add(field, "is only for Notice Responses") if self[field].present? }
  end

  def related_return_is_another
    return unless related_tax_return_id.present? && related_tax_return_id == id

    errors.add(:related_tax_return_id, "must be another return")
  end
end
