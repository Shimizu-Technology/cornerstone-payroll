# frozen_string_literal: true

# Something in imported Tax staff time that did not reconcile: an unmapped
# staff member, client, category or task, splits that don't add up to the
# recorded time, a held correction, a changed export. It stays listed until it
# clears on a later import or an authorized person records a disposition with
# a reason; a resolved item keeps that disposition and stays visible.
class TimekeepingHistoryReconciliationItem < ApplicationRecord
  STATUSES = %w[open cleared resolved].freeze

  # Recomputed from the current history on every completed import, so they
  # clear (or reopen) on their own.
  DERIVED_KINDS = %w[
    unmapped_staff staff_role_changed unmapped_client unmapped_category unmapped_task
    unassigned_time split_mismatch orphan_reference export_entry_missing
  ].freeze
  # Recorded when they happen; only a disposition closes them.
  EVENT_KINDS = %w[count_mismatch revision_conflict unauthorized_correction export_checksum_changed].freeze
  KINDS = (DERIVED_KINDS + EVENT_KINDS).freeze

  DISPOSITIONS = {
    "accept_as_is" => "Accept as recorded",
    "exclude" => "Leave out of reconciliation",
    "accept_correction" => "Accept the correction",
    "keep_prior_revision" => "Keep the earlier revision"
  }.freeze
  CORRECTION_DISPOSITIONS = %w[accept_correction keep_prior_revision].freeze

  belongs_to :company
  belongs_to :first_import, class_name: "TimekeepingHistoryImport"
  belongs_to :last_import, class_name: "TimekeepingHistoryImport"
  belongs_to :disposed_by_user, class_name: "User", optional: true

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }

  scope :unresolved, -> { where(status: "open") }

  def allowed_dispositions
    kind == "unauthorized_correction" ? CORRECTION_DISPOSITIONS : DISPOSITIONS.keys - CORRECTION_DISPOSITIONS
  end
end
