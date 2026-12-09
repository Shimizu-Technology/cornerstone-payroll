# frozen_string_literal: true

class Invoice < ApplicationRecord
  STATUSES = %w[draft open voided uncollectible].freeze
  ORIGINS = %w[native imported].freeze
  DISCOUNT_TYPES = %w[none percent amount].freeze
  PRIMARY_ARTIFACT_KINDS = %w[issued_pdf imported_original legacy_snapshot].freeze
  # 3 records the PDF style ("style"); earlier snapshots render with the
  # legacy layout.
  SNAPSHOT_VERSION = 3
  EMAIL_SUBJECT_MAX = 300
  EMAIL_BODY_MAX = 10_000

  belongs_to :company, optional: true
  belongs_to :organization
  belongs_to :invoice_recipient
  belongs_to :invoice_billing_profile
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :updated_by, class_name: "User", optional: true
  belongs_to :invoice_recurrence, optional: true

  has_many :line_items,
           -> { order(:position, :id) },
           class_name: "InvoiceLineItem",
           dependent: :destroy,
           inverse_of: :invoice
  has_many :artifacts, class_name: "InvoiceArtifact", dependent: :restrict_with_error
  has_many :events, -> { timeline }, class_name: "InvoiceEvent", dependent: :restrict_with_error
  has_many :payments, -> { chronological }, class_name: "InvoicePayment", dependent: :restrict_with_error
  has_many :credit_notes, -> { chronological }, class_name: "InvoiceCreditNote", dependent: :restrict_with_error
  has_many :deliveries, -> { chronological }, class_name: "InvoiceDelivery", dependent: :restrict_with_error
  has_many :send_schedules, class_name: "InvoiceSendSchedule", dependent: :restrict_with_error
  has_many :recurrences, class_name: "InvoiceRecurrence", foreign_key: :source_invoice_id, dependent: :restrict_with_error

  accepts_nested_attributes_for :line_items, allow_destroy: true

  before_validation :normalize_blanks
  before_validation :default_organization_from_company
  before_validation :default_billing_profile
  before_validation :assign_invoice_number, on: :create
  before_validation :apply_customer_defaults, on: :create
  before_validation :default_due_date
  before_validation :sync_total_amount
  include FinanceBookOwned

  validates :invoice_number, presence: true, uniqueness: { scope: :invoice_billing_profile_id }
  validates :invoice_date, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :origin, inclusion: { in: ORIGINS }
  validates :currency, inclusion: { in: %w[USD] }
  validates :total_amount, numericality: { greater_than_or_equal_to: 0 }
  validates :discount_type, inclusion: { in: DISCOUNT_TYPES }
  validates :discount_value, numericality: { greater_than_or_equal_to: 0 }
  # Limits apply when the email text is written or changed. Older rows may
  # hold longer text; unrelated saves (payments, status) must still work.
  validates :email_subject, length: { maximum: EMAIL_SUBJECT_MAX }, if: :will_save_change_to_email_subject?
  validates :email_body, length: { maximum: EMAIL_BODY_MAX }, if: :will_save_change_to_email_body?
  validate :discount_value_has_cent_precision
  validate :continuing_number_unique_ignoring_zeros, if: -> { will_save_change_to_invoice_number? || will_save_change_to_invoice_billing_profile_id? }
  validate :recipient_must_belong_to_organization
  validate :billing_profile_must_belong_to_organization
  validate :company_must_belong_to_organization
  validate :source_company_is_live
  validate :recurrence_must_belong_to_organization
  validate :tax_practice_recipient_needs_tax_invoice
  validate :finance_relations_must_belong_to_book
  validate :due_date_cannot_precede_invoice_date
  validate :service_period_order
  validate :discount_within_subtotal
  validate :must_have_line_items, if: :issued?
  validate :issued_financial_content_is_immutable, on: :update

  # The §7216 visibility scope (#976): leaves out every invoice that is
  # tagged tax_practice_origin or whose recipient is, for Payroll-only staff,
  # AI features, finance API tokens, reports and background sends. Only a
  # Tax-cleared admin (TaxPracticeInvoiceAccess) reaches those invoices.
  scope :payroll_visible, lambda {
    where(tax_practice_origin: false)
      .where.not(invoice_recipient_id: InvoiceRecipient.unscoped.where(tax_practice_origin: true).select(:id))
  }
  scope :recent, -> { order(invoice_date: :desc, created_at: :desc) }
  scope :visible, -> { where(archived: false) }
  scope :for_billing_profile, ->(profile_id) { where(invoice_billing_profile_id: profile_id) if profile_id.present? }
  scope :receivables, -> { where(status: %w[open uncollectible]) }

  def draft?
    status == "draft"
  end

  # The invoice or its recipient came from a Tax return (#976).
  def tax_practice_restricted?
    tax_practice_origin? || invoice_recipient&.tax_practice_origin? == true
  end

  def open?
    status == "open"
  end

  def voided?
    status == "voided"
  end

  def uncollectible?
    status == "uncollectible"
  end

  def issued?
    !draft?
  end

  # Compatibility predicates for older callers while the API/UI moves to issued/open language.
  def generated?
    open?
  end

  def sent?
    deliveries.any? || sent_at.present?
  end

  def paid?
    issued? && total_amount.positive? && balance_due.zero?
  end

  def archived?
    archived
  end

  def generated_or_later?
    issued?
  end

  def active_payments
    payments.reject(&:reversed?)
  end

  def issued_credits
    credit_notes.reject(&:voided?)
  end

  def amount_paid
    active_payments.sum { |payment| BigDecimal(payment.amount.to_s) }
  end

  def credit_total
    issued_credits.sum { |credit| BigDecimal(credit.total_amount.to_s) }
  end

  def balance_due
    return BigDecimal("0") if voided?

    [ BigDecimal(total_amount.to_s) - amount_paid - credit_total, BigDecimal("0") ].max
  end

  def subtotal_amount
    if origin == "imported" && line_items.empty?
      stored_subtotal = source_metadata&.fetch("gross_subtotal", nil)
      return BigDecimal(stored_subtotal.to_s) if stored_subtotal.present?

      total = BigDecimal(total_amount.to_s)
      return total + BigDecimal(discount_value.to_s) if discount_type == "amount"
      if discount_type == "percent" && BigDecimal(discount_value.to_s) < 100
        return (total / (1 - BigDecimal(discount_value.to_s) / 100)).round(2)
      end
      return total
    end

    # A line's blank quantity or rate counts as 0 here; the line normalizes
    # it the same way, but only after this runs.
    line_items.reject(&:marked_for_destruction?).sum(BigDecimal("0")) do |item|
      (BigDecimal((item.quantity || 0).to_s) * BigDecimal((item.rate || 0).to_s)).round(2, :half_up)
    end
  end

  def discount_amount
    case discount_type
    when "percent"
      (subtotal_amount * BigDecimal(discount_value.to_s) / 100).round(2)
    when "amount"
      BigDecimal(discount_value.to_s)
    else
      BigDecimal("0")
    end
  end

  def reader_status(as_of: PayrollBusinessClock.today)
    return "draft" if draft?
    return "voided" if voided?
    return "uncollectible" if uncollectible?
    return "paid" if paid?
    return "partially_paid" if amount_paid.positive? || credit_total.positive?
    return "overdue" if due_date.present? && due_date < as_of && balance_due.positive?

    "open"
  end

  def primary_artifact
    if artifacts.loaded?
      artifacts
        .select { |artifact| artifact.persisted? && artifact.kind.in?(PRIMARY_ARTIFACT_KINDS) }
        .max_by { |artifact| [ artifact.created_at, artifact.id ] }
    else
      artifacts
        .where(kind: PRIMARY_ARTIFACT_KINDS)
        .order(created_at: :desc, id: :desc)
        .first
    end
  end

  def issue!(actor:, snapshot: nil, issued_at: Time.current)
    with_lock do
      raise_invalid_transition!("Only draft invoices can be issued") unless draft?

      validate_reimbursement_review!
      prepare_number_for_issue!
      save!
      snapshot_payload = snapshot.presence || issued_snapshot(actor: actor, issued_at: issued_at)
      update!(
        status: "open",
        issued_at: issued_at,
        generated_at: issued_at,
        updated_by: actor,
        snapshot: snapshot_payload,
        snapshot_version: SNAPSHOT_VERSION
      )
    end
  end

  def prepare_number_for_issue!
    return unless draft? && invoice_number.to_s.start_with?("DRAFT-")

    update!(invoice_number: InvoiceNumberAllocator.call(billing_profile: invoice_billing_profile, invoice_date: invoice_date))
  end

  def due_date=(value)
    super
    self.due_date_manual = value.present?
  end

  def service_period_start=(value)
    super
    self.service_period_manual = true if value.present?
  end

  def service_period_end=(value)
    super
    self.service_period_manual = true if value.present?
  end

  def display_number
    invoice_number.to_s.start_with?("DRAFT-") ? "Draft" : invoice_number
  end

  def validate_reimbursement_review!
    return unless line_items.reject(&:marked_for_destruction?).any? do |line|
      line.line_kind == "reimbursement" && line.amount.zero?
    end

    errors.add(:line_items, "set this month's reimbursement amount or remove the line before issuing")
    raise ActiveRecord::RecordInvalid, self
  end

  # Billed fees, net of the invoice-level discount, exclude pass-through reimbursements.
  # This is not cash revenue or a historical general ledger.
  # Issued service-fee value with the invoice discount spread proportionally.
  # A block narrows which service-fee lines count (e.g. tax preparation).
  def service_fee_amount(&only)
    return BigDecimal("0") if draft? || voided? || subtotal_amount.zero?

    fees = line_items.select { |line| line.line_kind == "service_fee" && (only.nil? || only.call(line)) }
                     .sum(BigDecimal("0"), &:amount)
    (fees * total_amount / subtotal_amount).round(2, :half_up)
  end

  def mark_generated!(actor:, snapshot: nil)
    issue!(actor: actor, snapshot: snapshot)
  end

  def draft_snapshot(actor: nil)
    build_snapshot(actor: actor)
  end

  def generated_snapshot(actor:)
    issued_snapshot(actor: actor)
  end

  def issued_snapshot(actor:, issued_at: Time.current)
    build_snapshot(actor: actor, status: "open", generated_at: issued_at)
  end

  def void!(actor:, reason:)
    raise_invalid_transition!("A void reason is required") if reason.to_s.strip.blank?

    with_lock do
      raise_invalid_transition!("Draft invoices should be deleted instead of voided") if draft?
      raise_invalid_transition!("Paid invoices require payment reversal before voiding") if amount_paid.positive?
      raise_invalid_transition!("Credits applied to this invoice must be voided before it can be voided") if credit_total.positive?
      raise_invalid_transition!("Invoice is already voided") if voided?

      update!(status: "voided", voided_at: Time.current, updated_by: actor)
      InvoiceEvent.record!(invoice: self, event_type: "voided", actor: actor, metadata: { reason: reason })
    end
  end

  def mark_uncollectible!(actor:, reason:)
    raise_invalid_transition!("An uncollectible reason is required") if reason.to_s.strip.blank?

    with_lock do
      raise_invalid_transition!("Only open invoices can be marked uncollectible") unless open?
      raise_invalid_transition!("Paid invoices cannot be marked uncollectible") if paid?

      update!(status: "uncollectible", updated_by: actor)
      InvoiceEvent.record!(invoice: self, event_type: "marked_uncollectible", actor: actor, metadata: { reason: reason })
    end
  end

  def archive!(actor:)
    with_lock do
      unless archived?
        update!(archived: true, archived_at: Time.current, updated_by: actor)
        InvoiceEvent.record!(invoice: self, event_type: "archived", actor: actor)
      end
    end
    self
  end

  def restore!(actor:)
    with_lock do
      if archived?
        update!(archived: false, archived_at: nil, updated_by: actor)
        InvoiceEvent.record!(invoice: self, event_type: "restored", actor: actor)
      end
    end
    self
  end

  # Backward-compatible action entry point. Paid and sent are evidence-backed actions now.
  def update_status!(next_status, actor:)
    case next_status.to_s
    when "generated", "open"
      issue!(actor: actor)
    when "voided"
      void!(actor: actor, reason: "Status updated by operator")
    when "archived"
      archive!(actor: actor)
    when "uncollectible"
      mark_uncollectible!(actor: actor, reason: "Status updated by operator")
    when "paid"
      raise_invalid_transition!("Record a payment or credit instead of marking an invoice paid")
    when "sent"
      raise_invalid_transition!("Record a delivery instead of changing the financial status")
    when "draft"
      raise_invalid_transition!("Issued invoices cannot return to draft")
    else
      raise_invalid_transition!("Invoice status is not valid")
    end
  end

  private

  def source_company_is_live
    if company&.demo?
      errors.add(:base, Company::DEMO_UNAVAILABLE_MESSAGE)
    elsif company&.test_workspace?
      errors.add(:company, "practice copies cannot be used for real invoices")
    end
  end

  def finance_book_parent
    invoice_recurrence || invoice_billing_profile || invoice_recipient
  end

  def finance_relations_must_belong_to_book
    return if finance_book.blank?

    { invoice_recipient: invoice_recipient, invoice_billing_profile: invoice_billing_profile,
      invoice_recurrence: invoice_recurrence }.each do |relation, record|
      next if record.blank? || record.finance_book_id == finance_book_id

      errors.add(relation, "must belong to the same financial book")
    end
  end

  def normalize_blanks
    self.status = status.presence || "draft"
    self.origin = origin.presence || "native"
    self.currency = currency.to_s.strip.upcase.presence || "USD"
    self.invoice_number = invoice_number.to_s.strip.presence || (invoice_number_in_database if persisted? && draft?)
    self.customer_reference = customer_reference.to_s.strip.presence
    self.notes = notes.to_s.strip.presence
    self.payment_terms = payment_terms.to_s.strip.presence
    # Only text being written is normalized; saved text is kept as it was.
    self.email_subject = email_subject.to_s.squish.presence if new_record? || will_save_change_to_email_subject?
    self.email_body = email_body.to_s.strip.presence if new_record? || will_save_change_to_email_body?
    self.source_metadata = source_metadata.presence || {}
    self.discount_type = discount_type.presence || "none"
    self.discount_value = 0 if discount_value.nil?
  end

  def assign_invoice_number
    return if invoice_number.present?
    return unless invoice_billing_profile&.persisted? && invoice_date.present?

    if invoice_billing_profile.numbering_style == "continuing" && draft?
      self.invoice_number = "DRAFT-#{SecureRandom.uuid}"
      return
    end

    self.invoice_number = InvoiceNumberAllocator.call(
      billing_profile: invoice_billing_profile,
      invoice_date: invoice_date
    )
  end

  def apply_customer_defaults
    return unless draft?

    self.payment_terms ||= invoice_recipient&.payment_terms.presence || invoice_billing_profile&.default_payment_terms
    first_fee = line_items.reject(&:marked_for_destruction?).find { |line| line.line_kind == "service_fee" }
    if first_fee && (!first_fee.rate_came_from_user? || first_fee.rate_before_type_cast.nil?) && invoice_recipient&.default_rate.present?
      first_fee.rate = invoice_recipient.default_rate
    end
  end

  def default_due_date
    return unless draft? && !due_date_manual? && invoice_date.present?

    days = payment_terms.to_s.match(/\ANet\s+(\d+)\z/i)&.captures&.first
    return unless days || payment_terms.to_s.casecmp?("Due on receipt")

    self[:due_date] = if days
      invoice_date + days.to_i
    elsif payment_terms.to_s.casecmp?("Due on receipt")
      invoice_date
    end
  end

  def sync_total_amount
    return if persisted? && status_in_database != "draft"

    return if origin == "imported" && line_items.empty? && total_amount.present?

    self.total_amount = [ subtotal_amount - discount_amount, BigDecimal("0") ].max
  end

  def default_organization_from_company
    self.organization ||= company&.organization
  end

  def default_billing_profile
    return if invoice_billing_profile.present? || organization.blank?

    self.invoice_billing_profile = InvoiceBillingProfile.ensure_default_for!(
      organization, finance_book: finance_book || invoice_recipient&.finance_book || invoice_recurrence&.finance_book
    )
  end

  def recipient_must_belong_to_organization
    return if invoice_recipient.blank? || organization_id.blank?
    return if invoice_recipient.organization_id == organization_id

    errors.add(:invoice_recipient, "must belong to the same organization")
  end

  def billing_profile_must_belong_to_organization
    return if invoice_billing_profile.blank? || organization_id.blank?
    return if invoice_billing_profile.organization_id == organization_id

    errors.add(:invoice_billing_profile, "must belong to the same organization")
  end

  def company_must_belong_to_organization
    return if company.blank? || organization_id.blank?
    return if company.organization_id == organization_id

    errors.add(:company, "must belong to the same organization")
  end

  def recurrence_must_belong_to_organization
    return if invoice_recurrence.blank? || organization_id.blank? || invoice_recurrence.organization_id == organization_id

    errors.add(:invoice_recurrence, "must belong to the same organization")
  end

  # A Tax Practice recipient is billed only on Tax Practice invoices, which
  # never recur.
  def tax_practice_recipient_needs_tax_invoice
    if invoice_recipient&.tax_practice_origin? && !tax_practice_origin?
      errors.add(:invoice_recipient, "is a Tax Practice recipient")
    end
    errors.add(:invoice_recurrence, "can't generate a Tax Practice invoice") if tax_practice_origin? && invoice_recurrence_id.present?
  end

  def due_date_cannot_precede_invoice_date
    return if due_date.blank? || invoice_date.blank? || due_date >= invoice_date

    errors.add(:due_date, "cannot be before the invoice date")
  end

  def service_period_order
    return if service_period_start.blank? || service_period_end.blank? || service_period_end >= service_period_start

    errors.add(:service_period_end, "cannot be before the service period start")
  end

  def discount_within_subtotal
    return unless discount_type.in?(DISCOUNT_TYPES)

    if discount_type == "percent" && BigDecimal(discount_value.to_s) > 100
      errors.add(:discount_value, "cannot exceed 100 percent")
    elsif discount_type == "amount" && BigDecimal(discount_value.to_s) > subtotal_amount
      errors.add(:discount_value, "cannot exceed the subtotal")
    elsif discount_type == "none" && BigDecimal(discount_value.to_s).positive?
      errors.add(:discount_value, "must be zero without a discount")
    end
  end

  def discount_value_has_cent_precision
    raw_value = discount_value_before_type_cast
    return if raw_value.nil?

    value = BigDecimal(raw_value.to_s)
    errors.add(:discount_value, "cannot have more than two decimal places") unless value.finite? && value == value.round(2)
  rescue ArgumentError, TypeError
    errors.add(:discount_value, "must be a valid amount")
  end

  def must_have_line_items
    return if line_items.reject(&:marked_for_destruction?).any?

    errors.add(:line_items, "must include at least one line item")
  end

  def issued_financial_content_is_immutable
    return unless status_was.in?(%w[open voided uncollectible])

    protected_changes = changes.keys & %w[
      company_id invoice_billing_profile_id invoice_recipient_id invoice_number invoice_date due_date currency
      customer_reference service_period_start service_period_end total_amount payment_terms snapshot origin
      discount_type discount_value
    ]
    return if protected_changes.empty?

    errors.add(:base, "Issued invoice financial content is immutable")
  end

  def raise_invalid_transition!(message)
    errors.add(:status, message)
    raise ActiveRecord::RecordInvalid, self
  end

  def build_snapshot(actor:, status: self.status, generated_at: Time.current)
    {
      "version" => SNAPSHOT_VERSION,
      "generated_at" => generated_at.iso8601,
      "generated_by" => actor && { "id" => actor.id, "name" => actor.name, "email" => actor.email },
      "invoice" => {
        "id" => id,
        "invoice_number" => invoice_number,
        "invoice_date" => invoice_date&.iso8601,
        "due_date" => due_date&.iso8601,
        "currency" => currency,
        "customer_reference" => customer_reference,
        "origin" => origin,
        "service_period_start" => service_period_start&.iso8601,
        "service_period_end" => service_period_end&.iso8601,
        "status" => status,
        "payment_terms" => payment_terms,
        "notes" => notes,
        "email_subject" => email_subject,
        "email_body" => email_body,
        "total_amount" => total_amount.to_s,
        "subtotal_amount" => subtotal_amount.to_s,
        "discount_type" => discount_type,
        "discount_value" => discount_value.to_s,
        "discount_amount" => discount_amount.to_s
      },
      "billing_profile" => billing_profile_snapshot,
      "recipient" => recipient_snapshot,
      "style" => invoice_billing_profile&.invoice_style&.to_snapshot,
      "line_items" => line_items.reject(&:marked_for_destruction?).sort_by { |item| [ item.position.to_i, item.id.to_i ] }.map do |item|
        {
          "line_kind" => item.line_kind,
          "item_name" => item.item_name,
          "description_template" => item.description_template,
          "description" => item.description,
          "quantity" => item.quantity.to_s,
          "rate" => item.rate.to_s,
          "amount" => item.amount.to_s,
          "service_date" => item.service_date&.iso8601,
          "position" => item.position
        }
      end
    }
  end

  def billing_profile_snapshot
    profile = invoice_billing_profile
    {
      "id" => profile&.id,
      "name" => profile&.name,
      "legal_name" => profile&.legal_name,
      "website" => profile&.website,
      "phone" => profile&.phone,
      "email" => profile&.email,
      "address" => profile&.address,
      "payment_instructions" => profile&.payment_instructions,
      "default_payment_terms" => profile&.default_payment_terms,
      "remit_to" => profile&.remit_to,
      "footer_note" => profile&.footer_note,
      "logo_storage_key" => profile&.logo_storage_key,
      "logo_content_type" => profile&.logo_content_type,
      "logo_sha256" => profile&.logo_sha256
    }
  end

  def recipient_snapshot
    recipient = invoice_recipient
    {
      "id" => recipient&.id,
      "name" => recipient&.name,
      "email" => recipient&.email,
      "address" => recipient&.address,
      "payment_terms" => recipient&.payment_terms
    }
  end

  # "7055" and "07055" are the same number: an all-digit invoice number (an
  # issued continuing number, an imported original, an edit) may not repeat
  # another invoice's number from the same sender with or without leading
  # zeros, whichever was entered first. The unique index
  # index_invoices_on_billing_profile_normalized_number enforces the same
  # rule for saves that race past this check.
  def continuing_number_unique_ignoring_zeros
    return unless invoice_billing_profile_id && invoice_number.to_s.match?(/\A\d+\z/)

    other = Invoice.where(invoice_billing_profile_id: invoice_billing_profile_id).where.not(id: id)
                   .where("invoice_number ~ '^[0-9]+$' AND ltrim(invoice_number, '0') = ?", invoice_number.to_s.sub(/\A0+/, ""))
                   .pick(:invoice_number)
    errors.add(:invoice_number, "#{invoice_number} is the same number as #{other}, already used by this sender") if other
  end
end
