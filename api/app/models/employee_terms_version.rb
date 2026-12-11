# frozen_string_literal: true

# The Employee App Terms of Use and Privacy Notice versions (counsel tracker
# item 1). Rows are immutable: counsel's approval inserts a new approved
# version. The switch readiness check reads the current version's status.
# Rows come from the employee_terms:publish task or from publishing an
# EmployeeLegalText (EmployeeLegalTexts::Publish), whose published_at is the
# effective date and may be in the future.
class EmployeeTermsVersion < ApplicationRecord
  TITLE = "Employee App Terms"
  validates :text_digest, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true

  STATUSES = %w[draft approved].freeze

  validates :version, presence: true, uniqueness: true, length: { maximum: 80 }
  validates :status, inclusion: { in: STATUSES }
  validates :terms_url, :privacy_url, presence: true, length: { maximum: 500 },
    format: { with: %r{\A(https://[^\s]+|/[^/\s][^\s]*)\z}, message: "must be an https:// address or a site path" }
  validates :published_at, presence: true

  scope :latest_first, -> { order(published_at: :desc, id: :desc) }
  # A row recorded ahead of its published_at (an effective date set when
  # publishing) waits for that time; any other row is in effect as recorded.
  scope :in_effect, ->(at = Time.current) { where(published_at: ..at).or(where("published_at <= created_at")) }

  def readonly?
    persisted?
  end

  # The latest version in effect, approved or not: what employees are shown
  # and asked to accept. Its status tells the switch whether review is done.
  def self.current(at: Time.current)
    in_effect(at).latest_first.first
  end

  def approved?
    status == "approved"
  end
end
