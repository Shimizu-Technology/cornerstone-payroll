# frozen_string_literal: true

# A named document a Tax firm asked a client for, on one return (p2.56). It
# is needed until a file or paper copy comes in (received) or staff say it's
# no longer needed (cancelled); it is never deleted.
#
# ask_round goes up when staff ask again for something that was already in
# or was cancelled, or ask differently (a new reason) for one still needed,
# so an upload that started before they did can't answer the new ask. TaxDocumentRequestGuards holds the same rules in PostgreSQL:
# a portal session only turns a needed request into a received one, with its
# own upload.
class TaxDocumentRequest < ApplicationRecord
  include TaxPracticeRecord

  STATUSES = %w[needed received cancelled].freeze
  RECEIVED_VIA = %w[portal staff_file paper].freeze
  # A client never supplies the firm's own drafts and finished returns.
  CATEGORIES = (TaxReturnDocument::CATEGORIES - %w[draft_return final_return]).freeze
  FILE_PROBLEMS = %w[infected error].freeze
  MAX_LABEL = 120
  MAX_NOTE = 500
  MAX_REASON = 300

  belongs_to :tax_client
  belongs_to :tax_return
  belongs_to :tax_return_document, optional: true
  belongs_to :asked_by, class_name: "User", optional: true
  belongs_to :received_by, class_name: "User", optional: true
  belongs_to :cancelled_by, class_name: "User", optional: true

  attr_readonly :tax_client_id, :tax_return_id

  before_validation :normalize_fields

  validates :label, presence: true, length: { maximum: MAX_LABEL }
  validates :category, inclusion: { in: CATEGORIES }
  validates :note, length: { maximum: MAX_NOTE }
  validates :ask_again_reason, length: { maximum: MAX_REASON }
  validates :status, inclusion: { in: STATUSES }
  validates :received_via, inclusion: { in: RECEIVED_VIA }, allow_nil: true
  validates :file_problem, inclusion: { in: FILE_PROBLEMS }, allow_nil: true
  validates :ask_round, numericality: { only_integer: true, in: 1..1_000 }
  validates :asked_at, presence: true
  validate { parent_in_same_organization(:tax_client) }
  validate { parent_in_same_organization(:tax_return) }

  scope :needed, -> { where(status: "needed") }
  scope :not_cancelled, -> { where.not(status: "cancelled") }
  scope :ordered, -> { order(:id) }

  def needed?
    status == "needed"
  end

  def received?
    status == "received"
  end

  def cancelled?
    status == "cancelled"
  end

  # Puts a file or paper copy on the request. via: portal, staff_file or paper.
  def receive!(via:, document: nil, by: nil, now: Time.current)
    update!(status: "received", received_via: via, tax_return_document_id: document&.id, received_by: by, received_at: now,
      file_problem: nil)
  end

  # The file that answered these requests is gone: the virus check refused it
  # (file_problem) or staff deleted it (by). Each goes back to needed, unless
  # staff have asked for the same name again since: then that open request
  # carries the need, and this one is closed. Yields each request and the open
  # one that stands in for it, if any. Call it with the return locked, so
  # nobody asks for the same name meanwhile.
  def self.file_lost!(document, file_problem: nil, by: nil, reason: nil, now: Time.current)
    scope = for_organization(document.organization_id).where(tax_return_id: document.tax_return_id)
    scope.where(tax_return_document_id: document.id, status: "received").order(:id).lock.each do |request|
      open = scope.needed.where("lower(btrim(label)) = lower(btrim(?))", request.label).lock.first
      if open
        request.update!(needed_again_attributes.merge(status: "cancelled", cancelled_at: now, cancelled_by_id: by&.id,
          file_problem: file_problem))
        open.update!(file_problem: file_problem) if file_problem
      else
        request.update!(needed_again_attributes.merge({ file_problem: file_problem, ask_again_reason: reason }.compact))
      end
      yield request, open
    end
  end

  # What a request looks like once it is needed again.
  def self.needed_again_attributes
    { status: "needed", received_at: nil, received_via: nil, received_by_id: nil, tax_return_document_id: nil,
      cancelled_at: nil, cancelled_by_id: nil, file_problem: nil }
  end

  private

  def normalize_fields
    self.label = label.to_s.gsub(/[[:cntrl:]]/, " ").squish.presence
    self.category = category.to_s.strip.downcase.presence || "other"
    self.note = note.to_s.strip.presence
    self.ask_again_reason = ask_again_reason.to_s.squish.presence
  end
end
