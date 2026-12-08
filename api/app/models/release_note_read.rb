# frozen_string_literal: true

# Per-user, per-audience read cursor for "What's new" unread tracking and
# one-time major login banner dismissal. Organization-scoped under RLS.
class ReleaseNoteRead < ApplicationRecord
  belongs_to :organization
  belongs_to :user
  belongs_to :dismissed_major_note, class_name: "ReleaseNote", optional: true

  validates :audience, inclusion: { in: ReleaseNote::AUDIENCES }
  validates :audience, uniqueness: { scope: %i[organization_id user_id] }
  validate :user_belongs_to_organization
  validate :dismissed_major_note_belongs_to_organization

  scope :for_user_and_audience, ->(organization_id:, user_id:, audience:) do
    where(organization_id: organization_id, user_id: user_id, audience: audience)
  end

  def self.mark_all_seen!(organization_id:, user:, audience:, seen_at: Time.current)
    effective_seen_at = seen_at || Time.current
    record = find_or_initialize_by(organization_id: organization_id, user_id: user.id, audience: audience)
    record.last_seen_at = [ record.last_seen_at, effective_seen_at ].compact.max
    record.save!
    record
  rescue ActiveRecord::RecordNotUnique
    record = find_by!(organization_id: organization_id, user_id: user.id, audience: audience)
    record.update!(last_seen_at: [ record.last_seen_at, effective_seen_at ].compact.max)
    record
  end

  def self.dismiss_major!(organization_id:, user:, audience:, note:)
    effective_dismissed_at = note.published_at || Time.current
    record = find_or_initialize_by(organization_id: organization_id, user_id: user.id, audience: audience)
    record.dismissed_major_note = note
    record.dismissed_major_at = [ record.dismissed_major_at, effective_dismissed_at ].compact.max
    record.save!
    record
  rescue ActiveRecord::RecordNotUnique
    record = find_by!(organization_id: organization_id, user_id: user.id, audience: audience)
    record.update!(
      dismissed_major_note: note,
      dismissed_major_at: [ record.dismissed_major_at, effective_dismissed_at ].compact.max
    )
    record
  end

  private

  def user_belongs_to_organization
    return if user.blank? || organization_id.blank?
    return if user.super_admin? || user.organization_id == organization_id

    errors.add(:user, "must belong to this organization")
  end

  def dismissed_major_note_belongs_to_organization
    return if dismissed_major_note.blank? || organization_id.blank?
    return if dismissed_major_note.organization_id == organization_id

    errors.add(:dismissed_major_note, "must belong to this organization")
  end
end
