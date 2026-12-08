# frozen_string_literal: true

# One client, category or task choice mirrored read-only from Cornerstone Tax
# (the work choices feed). Tax is the only place these are edited. Rows are
# never deleted: a choice Tax archives, deactivates or merges away becomes
# unavailable for new time here, while work already recorded keeps the
# attribution it was recorded with (TimekeepingWorkAttribution).
class TimekeepingPracticeChoice < ApplicationRecord
  KINDS = %w[client category task].freeze
  STATUSES = %w[active archived merged].freeze
  DEFAULT_SOURCE = "cornerstone_tax"

  belongs_to :company

  scope :active, -> { where(status: "active") }
  scope :of_kind, ->(kind) { where(kind: kind) }
  # The internal client first, then Tax's own order for categories and tasks
  # (clients carry no position), then by name.
  scope :ordered, -> { order(Arel.sql("CASE WHEN system_kind = 'internal' THEN 0 ELSE 1 END, position ASC NULLS LAST, lower(name) ASC, id ASC")) }

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :source_id, presence: true
  validates :name, presence: true, length: { maximum: 240 }
  validate :shape_matches_kind

  KINDS.each do |kind|
    define_method(:"#{kind}?") { self.kind == kind }
  end

  def active?
    status == "active"
  end

  def internal_client?
    client? && system_kind == "internal"
  end

  # The choice a merged client's work now belongs to, for the refresh prompt.
  def current_replacement
    return nil unless status == "merged" && current_source_id

    self.class.active.find_by(company_id: company_id, source_instance: source_instance, kind: "client", source_id: current_source_id)
  end

  def parent_category
    return nil unless task?

    self.class.find_by(company_id: company_id, source_instance: source_instance, kind: "category", source_id: parent_source_id)
  end

  private

  def shape_matches_kind
    errors.add(:parent_source_id, "is needed for a task and only a task") if task? != parent_source_id.present?
    errors.add(:status, "merged applies to clients only") if status == "merged" && !client?
    errors.add(:merged_into_source_id, "is only for a merged client") if status != "merged" && merged_into_source_id.present?
  end
end
