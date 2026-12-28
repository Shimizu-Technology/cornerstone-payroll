# frozen_string_literal: true

require "digest"

class InvoiceSendSchedule < ApplicationRecord
  STATUSES = %w[pending queued sending sent failed cancelled].freeze
  SEND_LOCK_NAMESPACE = 714_291

  belongs_to :organization
  belongs_to :invoice
  belongs_to :created_by, class_name: "User", optional: true
  include FinanceBookOwned

  validates :status, inclusion: { in: STATUSES }
  validates :send_at, presence: true
  # Limits apply to text reviewed before a send (a pending schedule being
  # created or edited). Text frozen when a send is claimed, and existing
  # rows, are kept as they are so claims and retries always work.
  validates :rendered_subject, length: { maximum: Invoice::EMAIL_SUBJECT_MAX }, if: -> { reviewed_text_changed?(:rendered_subject) }
  validates :rendered_body, length: { maximum: Invoice::EMAIL_BODY_MAX }, if: -> { reviewed_text_changed?(:rendered_body) }
  validate :invoice_belongs_to_organization
  validate :invoice_belongs_to_book
  validate :recipients_are_valid
  # Tax Practice invoices use PDF or manual delivery (#976);
  # refuse_tax_practice_invoice_automation refuses the same in PostgreSQL.
  validate :invoice_not_tax_practice, if: -> { new_record? || status.in?(%w[pending queued sending]) }

  scope :due, ->(at = Time.current) { where(status: "pending").where("send_at <= ?", at) }

  def self.normalize_recipients(values)
    Array(values).flat_map { |value| value.to_s.split(/[;,]/) }.map(&:strip).reject(&:blank?).uniq
  end

  # Held on its own connection (DedicatedAdvisoryLock) for the whole send, so
  # provider I/O needs no row lock or open application transaction. A pooler
  # can't strand it on a shared backend, and a worker that dies frees it at
  # once. Returns false when another sender holds it.
  def self.with_active_send_lock(id, &)
    DedicatedAdvisoryLock.with_lock(send_lock_key(id), wait_seconds: 0, &)
  rescue DedicatedAdvisoryLock::Unavailable
    false
  end

  # Call only inside a transaction. A recovery attempt cannot overtake a sender
  # that still holds the send lock for this schedule (the same key).
  def self.recovery_lock_available?(id)
    locked = connection.exec_query("SELECT pg_try_advisory_xact_lock($1)", "InvoiceSendSchedule recovery lock",
                                   [ ActiveRecord::Relation::QueryAttribute.new("lock_key", send_lock_key(id), ActiveRecord::Type::Integer.new(limit: 8)) ])
                       .rows.first.first
    ActiveModel::Type::Boolean.new.cast(locked)
  end

  def self.send_lock_key(id)
    Digest::SHA256.digest("invoice_send_schedule:#{SEND_LOCK_NAMESPACE}:#{Integer(id)}")[0, 8].unpack1("q>")
  end
  private_class_method :send_lock_key

  UNCONFIRMED_ERROR = "Not confirmed by the email service"
  INTERRUPTED_ERROR = "Sending was interrupted"

  # first_claimed_at is when this send was first handed to the email service,
  # under its provider key (invoice-send-<id>); the sender stamps it just
  # before handing over. Blank means the email service never had it. (Sends
  # claimed before this rule stamped it at the claim, so they count as handed
  # over: the safe side.)
  def handed_over? = first_claimed_at.present?

  # A stopped send the email service may have taken: it may have gone out.
  def delivery_unknown?
    status == "failed" && handed_over?
  end

  private

  def invoice_not_tax_practice
    errors.add(:invoice, "is a Tax Practice invoice and can't be emailed on a schedule") if invoice&.tax_practice_restricted?
  end

  def reviewed_text_changed?(attribute)
    status == "pending" && will_save_change_to_attribute?(attribute)
  end

  def finance_book_parent
    invoice
  end

  def invoice_belongs_to_book
    return if invoice.blank? || finance_book.blank? || invoice.finance_book_id == finance_book_id

    errors.add(:invoice, "must belong to the same financial book")
  end

  def invoice_belongs_to_organization
    return if invoice.blank? || organization.blank? || invoice.organization_id == organization_id

    errors.add(:invoice, "must belong to the same organization")
  end

  def recipients_are_valid
    if recipients.blank? || recipients.size > 10 || recipients.any? { |email| email !~ URI::MailTo::EMAIL_REGEXP }
      errors.add(:recipients, "must contain 1 to 10 valid email addresses")
    end
  end
end
