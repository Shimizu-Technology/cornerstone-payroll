# frozen_string_literal: true

# Per-note read and major-banner dismissal receipt for "What's new".
# One row per (organization, user, release_note) under organization-scoped RLS.
class ReleaseNoteRead < ApplicationRecord
  belongs_to :organization
  belongs_to :user
  belongs_to :release_note

  validates :release_note_id, uniqueness: { scope: :user_id }
  validate :read_or_dismissed_present
  validate :user_belongs_to_organization
  validate :release_note_belongs_to_organization

  scope :for_user, ->(organization_id:, user_id:) do
    where(organization_id: organization_id, user_id: user_id)
  end

  def self.mark_read!(organization_id:, user:, release_note_ids:, read_at: Time.current)
    ids = Array(release_note_ids).filter_map do |raw|
      str = raw.to_s.strip
      str.to_i if str.match?(/\A[1-9]\d{0,17}\z/)
    end.uniq
    return [] if ids.empty?

    validate_user_organization!(organization_id: organization_id, user: user)

    scoped_ids = ReleaseNote.where(organization_id: organization_id, id: ids).pluck(:id)
    return [] if scoped_ids.empty?

    timestamp = (read_at || Time.current).utc
    now = Time.current.utc
    rows = scoped_ids.map do |note_id|
      {
        organization_id: organization_id,
        user_id: user.id,
        release_note_id: note_id,
        read_at: timestamp,
        dismissed_at: nil,
        created_at: now,
        updated_at: now
      }
    end

    upsert_all(
      rows,
      unique_by: %i[user_id release_note_id],
      on_duplicate: Arel.sql(<<~SQL.squish)
        read_at = COALESCE(release_note_reads.read_at, EXCLUDED.read_at),
        updated_at = CASE
          WHEN release_note_reads.read_at IS NULL THEN EXCLUDED.updated_at
          ELSE release_note_reads.updated_at
        END
      SQL
    )

    scoped_ids
  end

  def self.dismiss_major!(organization_id:, user:, note:, dismissed_at: Time.current)
    validate_receipt_context!(organization_id: organization_id, user: user, note: note)

    timestamp = (dismissed_at || Time.current).utc
    now = Time.current.utc

    upsert_all(
      [
        {
          organization_id: organization_id,
          user_id: user.id,
          release_note_id: note.id,
          read_at: nil,
          dismissed_at: timestamp,
          created_at: now,
          updated_at: now
        }
      ],
      unique_by: %i[user_id release_note_id],
      on_duplicate: Arel.sql(<<~SQL.squish)
        dismissed_at = GREATEST(release_note_reads.dismissed_at, EXCLUDED.dismissed_at),
        updated_at = CASE
          WHEN release_note_reads.dismissed_at IS NULL OR EXCLUDED.dismissed_at > release_note_reads.dismissed_at THEN EXCLUDED.updated_at
          ELSE release_note_reads.updated_at
        END
      SQL
    )

    find_by!(user_id: user.id, release_note_id: note.id)
  end

  private_class_method def self.validate_user_organization!(organization_id:, user:)
    return if user.present? && organization_id.present? && (user.super_admin? || user.organization_id == organization_id)

    record = new(organization_id: organization_id, user: user, read_at: Time.current)
    record.valid?
    raise ActiveRecord::RecordInvalid, record
  end

  private_class_method def self.validate_receipt_context!(organization_id:, user:, note:)
    if user.present? && note.present? && organization_id.present? &&
        (user.super_admin? || user.organization_id == organization_id) &&
        note.organization_id == organization_id
      return
    end

    record = new(organization_id: organization_id, user: user, release_note: note, dismissed_at: Time.current)
    record.valid?
    raise ActiveRecord::RecordInvalid, record
  end

  private

  def read_or_dismissed_present
    return if read_at.present? || dismissed_at.present?

    errors.add(:base, "Either read_at or dismissed_at must be present")
  end

  def user_belongs_to_organization
    return if user.blank? || organization_id.blank?
    return if user.super_admin? || user.organization_id == organization_id

    errors.add(:user, "must belong to this organization")
  end

  def release_note_belongs_to_organization
    return if release_note.blank? || organization_id.blank?
    return if release_note.organization_id == organization_id

    errors.add(:release_note, "must belong to this organization")
  end
end
