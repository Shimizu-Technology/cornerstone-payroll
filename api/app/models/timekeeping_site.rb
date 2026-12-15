# frozen_string_literal: true

class TimekeepingSite < ApplicationRecord
  STATUSES = %w[active archived].freeze
  MIN_GEOFENCE_RADIUS_METERS = 25
  MAX_GEOFENCE_RADIUS_METERS = 3000

  belongs_to :company
  belongs_to :created_by_user, class_name: "User"
  belongs_to :archived_by_user, class_name: "User", optional: true
  belongs_to :location_set_by_user, class_name: "User", optional: true

  has_many :worker_assignment_sites, class_name: "TimekeepingWorkerAssignmentSite", foreign_key: :site_id, dependent: :restrict_with_error
  has_many :work_choice_records, class_name: "TimekeepingWorkChoiceRecord", foreign_key: :site_id, dependent: :restrict_with_error

  scope :active, -> { where(status: "active") }
  scope :archived, -> { where(status: "archived") }
  scope :pinned, -> { where.not(latitude: nil) }
  scope :ordered, -> { order(Arel.sql("CASE WHEN status = 'active' THEN 0 ELSE 1 END, lower(name) ASC, id ASC")) }

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 120 }
  validates :code, length: { maximum: 40 }, allow_nil: true
  validates :timezone, presence: true, length: { maximum: 64 }
  validates :status, inclusion: { in: STATUSES }
  validate :valid_timezone
  validate :archival_fields_consistent
  validate :location_pin_consistent

  def active?
    status == "active"
  end

  def archived?
    status == "archived"
  end

  def location_pinned?
    latitude.present? && longitude.present? && geofence_radius_meters.present?
  end

  private

  def normalize_fields
    self.name = name.to_s.strip
    self.location_label = location_label.is_a?(String) ? location_label.strip.presence : nil
    self.code = code.is_a?(String) ? code.strip.presence : nil
    self.timezone = timezone.to_s.strip.presence || PayrollBusinessClock::TIME_ZONE
  end

  def valid_timezone
    return if timezone.blank? || ActiveSupport::TimeZone[timezone].present?

    errors.add(:timezone, "is not a recognized time zone")
  end

  def archival_fields_consistent
    if active?
      errors.add(:archived_at, "must be blank while active") if archived_at.present?
      errors.add(:archived_by_user, "must be blank while active") if archived_by_user_id.present?
    elsif archived?
      errors.add(:archived_at, "must be present when archived") if archived_at.blank?
      errors.add(:archived_by_user, "must be present when archived") if archived_by_user_id.blank?
    end
  end

  # Mirrors timekeeping_sites_location_check: a pin is all or nothing.
  def location_pin_consistent
    fields = [ latitude, longitude, geofence_radius_meters, location_set_at, location_set_by_user_id ]
    if fields.all?(&:nil?)
      errors.add(:location_label, "must be blank without a pin") if location_label.present?
      return
    end
    return errors.add(:base, "A site pin needs a latitude, longitude, radius and who set it") if fields.any?(&:nil?)

    errors.add(:latitude, "must be between -90 and 90") unless latitude.between?(-90, 90)
    errors.add(:longitude, "must be between -180 and 180") unless longitude.between?(-180, 180)
    unless geofence_radius_meters.between?(MIN_GEOFENCE_RADIUS_METERS, MAX_GEOFENCE_RADIUS_METERS)
      errors.add(:geofence_radius_meters, "must be between #{MIN_GEOFENCE_RADIUS_METERS} and #{MAX_GEOFENCE_RADIUS_METERS} meters")
    end
    errors.add(:location_label, "is too long (maximum is 255 characters)") if location_label.to_s.length > 255
  end
end
