# frozen_string_literal: true

# Private screenshot attached to a ReleaseNote. Stored in private R2 storage
# and served only through authenticated endpoints that enforce note visibility.
class ReleaseNoteScreenshot < ApplicationRecord
  ALLOWED_CONTENT_TYPES = %w[image/png image/jpeg image/webp].freeze
  EXTENSIONS = {
    "image/png" => "png",
    "image/jpeg" => "jpg",
    "image/webp" => "webp"
  }.freeze
  MAX_BYTES = 5.megabytes
  MAX_PER_NOTE = 6

  belongs_to :organization
  belongs_to :release_note
  belongs_to :uploaded_by, class_name: "User", optional: true

  before_validation :normalize_fields

  validates :caption, presence: true, length: { maximum: 300 }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :storage_key, presence: true, length: { maximum: 500 }, uniqueness: true
  validates :content_type, inclusion: { in: ALLOWED_CONTENT_TYPES }
  validates :byte_size, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_BYTES }
  validates :sha256, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :original_filename, presence: true, length: { maximum: 255 }

  validate :organization_matches_release_note
  validate :note_screenshot_limit, on: :create

  scope :ordered, -> { order(position: :asc, id: :asc) }

  def safe_filename
    ext = EXTENSIONS.fetch(content_type, "png")
    "release-note-#{release_note_id}-screenshot-#{id}.#{ext}"
  end

  private

  def normalize_fields
    self.caption = caption.strip if caption.is_a?(String)
    self.storage_key = storage_key.strip if storage_key.is_a?(String)
    self.original_filename = File.basename(original_filename.to_s).strip.first(255) if original_filename.present?
  end

  def organization_matches_release_note
    return if release_note.blank? || organization_id.blank?
    return if release_note.organization_id == organization_id

    errors.add(:release_note, "must belong to this organization")
  end

  def note_screenshot_limit
    return if release_note.blank?
    return if release_note.release_note_screenshots.count < MAX_PER_NOTE

    errors.add(:base, "A release note can have at most #{MAX_PER_NOTE} screenshots")
  end
end
