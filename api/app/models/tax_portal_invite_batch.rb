# frozen_string_literal: true

# A group of Tax Client Portal invites a Tax admin started (bulk), or the
# email of one invite created on a client's Portal access page (single).
# TaxPortal::InviteBatch runs it; TaxPortalInviteBatchJob sends it.
#
# results holds one entry per client handled so far, keyed by the client's
# ID: { "outcome" => sent | skipped | failed, "reason" => a code (see
# TaxPortal::InviteBatch::REASONS), "template" => new | carried_over,
# "at" => ISO time }. Never an email address or a token.
class TaxPortalInviteBatch < ApplicationRecord
  include TaxPracticeRecord

  KINDS = %w[bulk single].freeze
  MAX_CLIENTS = 5_000
  REQUEST_KEY = /\A[A-Za-z0-9_-]{8,100}\z/

  belongs_to :started_by, class_name: "User"
  belongs_to :tax_client_account_link, optional: true

  validates :kind, inclusion: { in: KINDS }
  validates :request_key, format: { with: REQUEST_KEY }
  validates :tax_client_ids, presence: true, length: { maximum: MAX_CLIENTS }
  validates :started_at, presence: true
  validates :stopped_reason, length: { maximum: 200 }, allow_nil: true

  scope :bulk, -> { where(kind: "bulk") }
  scope :unfinished, -> { where(finished_at: nil) }

  def bulk? = kind == "bulk"
  def single? = kind == "single"
end
