# frozen_string_literal: true

class UserDailyActivity < ApplicationRecord
  class UnauthorizedScopeError < StandardError; end

  ROLE_GROUPS = %w[staff client employee].freeze

  # Organization-level table (exempt from company-scoped RLS like `users` and
  # `user_sessions`). Application reads should enter through the explicit
  # `.for_organization(org)` or `.for_platform(viewer: super_admin)` scopes.
  belongs_to :user
  belongs_to :organization

  validates :activity_date, presence: true
  validates :role_group, inclusion: { in: ROLE_GROUPS }
  validates :area, presence: true, length: { maximum: 120 }
  validates :hit_count, numericality: { only_integer: true, greater_than: 0 }
  validates :last_seen_at, presence: true
  validate :user_belongs_to_organization

  def self.for_organization(organization)
    raw_id = organization.is_a?(Organization) ? organization.id : organization
    org_id = Integer(raw_id, exception: false)
    raise ArgumentError, "organization must be an Organization or positive organization_id" unless org_id&.positive?

    where(organization_id: org_id)
  end

  def self.for_platform(viewer: nil)
    unless viewer&.super_admin?
      raise UnauthorizedScopeError,
        "Platform-wide UserDailyActivity reads require a super_admin viewer"
    end

    all
  end

  def self.role_group_for(user)
    return "staff" if user.staff_member?
    return "client" if user.client?

    "employee"
  end

  # Atomic daily rollup upsert — one row per (user, Guam business day, area).
  # Never stores query strings, freeform text, SSNs, amounts, or client IDs.
  def self.record_hit!(user:, area:, occurred_at: Time.current, organization_id: user.organization_id)
    return if user.organization_id.blank? || area.blank?

    if organization_id.to_i != user.organization_id.to_i
      raise ArgumentError, "organization_id must match the user's organization"
    end

    activity_date = PayrollBusinessClock.date_for(occurred_at)
    role_group = role_group_for(user)
    timestamp = occurred_at.utc

    sql = sanitize_sql_array([
      <<~SQL.squish,
        INSERT INTO user_daily_activities
          (user_id, organization_id, activity_date, role_group, area, hit_count, last_seen_at, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, 1, ?, ?, ?)
        ON CONFLICT (user_id, activity_date, area)
        DO UPDATE SET
          hit_count = user_daily_activities.hit_count + 1,
          role_group = EXCLUDED.role_group,
          last_seen_at = GREATEST(user_daily_activities.last_seen_at, EXCLUDED.last_seen_at),
          updated_at = EXCLUDED.updated_at
      SQL
      user.id,
      user.organization_id,
      activity_date,
      role_group,
      area,
      timestamp,
      timestamp,
      timestamp
    ])
    connection.execute(sql)
  end

  # A company transfer moves logins to another organization. A row is keyed
  # by user, day and area, not organization, so today's row would keep
  # counting for the old organization; it moves with the login. Earlier days
  # stay with the old organization as its history. Returns the rows moved.
  def self.move_current_day!(user_ids:, from_organization_id:, to_organization_id:, on: PayrollBusinessClock.today)
    where(user_id: user_ids, organization_id: from_organization_id, activity_date: on)
      .update_all(organization_id: to_organization_id, updated_at: Time.current)
  end

  private

  def user_belongs_to_organization
    return if user.blank? || organization_id.blank?
    return if user.organization_id == organization_id

    errors.add(:organization, "must match the user's organization")
  end
end
