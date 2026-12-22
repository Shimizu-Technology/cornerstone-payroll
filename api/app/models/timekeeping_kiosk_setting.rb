# frozen_string_literal: true

# A company's kiosk identification setting (spec 6.1, 8.1 M1). Companies
# without a row read the defaults through Timekeeping::KioskSettings.for.
class TimekeepingKioskSetting < ApplicationRecord
  IDENTIFICATION_MODES = %w[pin_only worker_code_and_pin].freeze
  BREAK_TYPES = %w[unpaid_meal].freeze # Default offering (lunch only) for companies without settings.
  # pin_length is the shortest PIN-only PIN the company allows; workers may
  # have a longer one, up to PIN_MAX. 6 is the default so no company changes.
  PIN_LENGTH_OPTIONS = [ 4, 5, 6 ].freeze
  DEFAULT_PIN_LENGTH = 6
  PIN_MAX = 8
  PAIRING_DURATION_OPTIONS = [ 30, 90, 180, 365 ].freeze
  DEFAULT_PAIRING_DURATION_DAYS = 90

  belongs_to :company
  belongs_to :updated_by_user, class_name: "User", optional: true

  before_validation :normalize_break_types

  validates :identification_mode, inclusion: { in: IDENTIFICATION_MODES }
  validates :pin_length, inclusion: { in: PIN_LENGTH_OPTIONS }
  validates :pairing_duration_days, inclusion: { in: PAIRING_DURATION_OPTIONS }
  validate :break_types_allowed

  def pin_only?
    identification_mode == "pin_only"
  end

  private

  # A check constraint can't express uniqueness inside an array simply.
  def normalize_break_types
    self.break_types = Array(break_types).map(&:to_s).uniq
  end

  def break_types_allowed
    errors.add(:break_types, "must be a supported break type") unless (break_types - TimekeepingBreak::BREAK_TYPES).empty?
    errors.add(:break_types, "must not repeat") unless break_types.uniq.size == break_types.size
  end
end
