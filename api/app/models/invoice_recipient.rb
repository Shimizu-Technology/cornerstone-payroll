# frozen_string_literal: true

class InvoiceRecipient < ApplicationRecord
  # Customers that may carry firm hours, cost or fees: no payroll client, or
  # a live client in the organization. A stale demo or practice-copy link
  # leaves the customer out of firm reports, and so does a Tax Practice
  # recipient (#976).
  scope :eligible_for_firm_reports, lambda { |organization|
    payroll_visible.where(organization_id: organization.id)
      .where("invoice_recipients.company_id IS NULL OR invoice_recipients.company_id IN (?)",
             Company.where(organization_id: organization.id).live_payroll.select(:id))
  }
  belongs_to :organization
  belongs_to :company, optional: true
  has_many :invoices, dependent: :restrict_with_error
  # Client profitability links (active or not) keep their history: a linked
  # customer is archived rather than deleted.
  has_many :work_hour_client_links, dependent: :restrict_with_error

  before_validation :normalize_blanks
  before_validation :default_organization_from_company
  include FinanceBookOwned

  validates :name, presence: true
  validates :default_rate, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :template_type, inclusion: { in: %w[standard hourly project tuition] }
  validate :company_must_belong_to_organization
  validate :source_company_is_live
  validate :tax_practice_recipient_has_no_company

  # The §7216 visibility scope (#976): a recipient a Tax return created is
  # hidden from every Payroll, AI and finance API surface. Invoice.payroll_visible
  # applies it to invoices.
  scope :payroll_visible, -> { where(tax_practice_origin: false) }
  # Customers a client profitability link may count under: eligible for firm
  # reports and in the book the report reads fees from. Links are found by a
  # Tax client's legacy ID, or its native ID once the organization's Tax
  # Practice timekeeping master is on (p4.05); a Tax Practice recipient never
  # qualifies either way.
  scope :linkable_for_profitability, lambda { |organization, finance_book|
    eligible_for_firm_reports(organization).where(finance_book_id: finance_book&.id)
  }
  scope :active, -> { where(active: true) }
  scope :alphabetical, -> { order(:name, :id) }

  private

  # A taxpayer recipient never points at a Payroll company.
  def tax_practice_recipient_has_no_company
    errors.add(:company, "can't be set on a Tax Practice recipient") if tax_practice_origin? && company_id.present?
  end

  def source_company_is_live
    if company&.demo?
      errors.add(:base, Company::DEMO_UNAVAILABLE_MESSAGE)
    elsif company&.test_workspace?
      errors.add(:company, "practice copies cannot be real billing recipients")
    end
  end

  def normalize_blanks
    self.email = email.to_s.strip.presence
    self.address = address.to_s.strip.presence
    self.invoice_prefix = invoice_prefix.to_s.strip.presence
    self.payment_terms = payment_terms.to_s.strip.presence
    self.notes = notes.to_s.strip.presence
    self.template_type = template_type.presence || "standard"
  end

  def default_organization_from_company
    self.organization ||= company&.organization
  end

  def company_must_belong_to_organization
    return if company.blank? || organization.blank?
    return if company.organization_id == organization_id

    errors.add(:company, "must belong to the recipient's organization")
  end
end
