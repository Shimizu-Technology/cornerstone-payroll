# frozen_string_literal: true

require "digest"

# Admin-edited wording for what employees agree to in the employee app: the
# Employee App Terms, the Privacy Notice, and the pay statement and W-2GU
# electronic-delivery consents. Drafts are editable; a published row never
# changes (#readonly? and the employee_legal_texts_immutable trigger).
# EmployeeLegalTexts::Publish writes the matching EmployeeTermsVersion or
# DeliveryDisclosure row, which the acceptance flows read.
#
# The body is a small Markdown subset, never HTML: "## Heading" lines, "- "
# bullet lines, blank lines between paragraphs, and **bold**. The web app
# renders it as React text (web/src/lib/legalText.tsx), so nothing in it can
# run as markup; HTML tags are refused here so the stored record stays plain.
class EmployeeLegalText < ApplicationRecord
  KINDS = %w[terms privacy pay_statements w2gu].freeze
  TERMS_KINDS = %w[terms privacy].freeze
  STATUSES = %w[draft published].freeze
  REVIEW_STATUSES = %w[pending approved].freeze
  DEFAULT_TITLES = {
    "terms" => EmployeeTermsVersion::TITLE,
    "privacy" => "Privacy Notice",
    "pay_statements" => "Electronic Pay Statement Delivery Consent",
    "w2gu" => "Electronic Form W-2GU Delivery Consent"
  }.freeze
  BODY_MAX = 60_000
  HTML_TAG = %r{<\s*/?\s*[a-z!][^>]*>}i
  CONTROL_CHARACTERS = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/

  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :updated_by, class_name: "User", optional: true
  belongs_to :published_by, class_name: "User", optional: true

  before_validation :normalize_text

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :review_status, inclusion: { in: REVIEW_STATUSES }
  validates :version_number, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :version_number, presence: true, if: :published?
  validates :title, presence: true, length: { maximum: 200 }
  validates :body, presence: true, length: { maximum: BODY_MAX }
  validates :review_notes, length: { maximum: 4_000 }
  validates :effective_at, :published_at, presence: true, if: :published?
  validate :plain_text_only

  scope :for_kind, ->(kind) { where(kind: kind.to_s) }
  scope :published, -> { where(status: "published") }
  scope :in_effect, ->(at = Time.current) { published.where(effective_at: ..at) }
  scope :latest_first, -> { order(effective_at: :desc, version_number: :desc) }

  def self.current_for(kind, at: Time.current)
    for_kind(kind).in_effect(at).latest_first.first
  end

  def self.next_version_number(kind)
    (for_kind(kind).maximum(:version_number) || 0) + 1
  end

  def readonly?
    persisted? && status_in_database == "published"
  end

  def published?
    status == "published"
  end

  def draft?
    status == "draft"
  end

  def approved?
    review_status == "approved"
  end

  def label
    version_number ? "v#{version_number}" : "Draft"
  end

  # The employee app page that shows this version (Terms and Privacy only).
  def public_path
    "/legal/#{kind}/#{version_number}" if TERMS_KINDS.include?(kind)
  end

  def digest
    Digest::SHA256.hexdigest(body.to_s)
  end

  private

  def normalize_text
    self.title = title.to_s.squish
    self.body = body.to_s.gsub(/\r\n?/, "\n").strip
    self.review_notes = review_notes.to_s.gsub(/\r\n?/, "\n").strip.presence
  end

  def plain_text_only
    { title: title, body: body, review_notes: review_notes }.each do |field, value|
      next if value.blank?

      errors.add(field, "can't contain HTML tags. Use ## for headings and - for bullet points.") if value.match?(HTML_TAG)
      errors.add(field, "contains characters that can't be shown") if value.match?(CONTROL_CHARACTERS)
    end
  end
end
