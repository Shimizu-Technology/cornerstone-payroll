# frozen_string_literal: true

class UserDailyActivity < ApplicationRecord
  class UnscopedReadError < StandardError; end
  class UnauthorizedScopeError < StandardError; end

  ROLE_GROUPS = %w[staff client employee].freeze

  # Organization-level table (exempt from company-scoped RLS like `users` and
  # `user_sessions`), so reads are guarded at the model layer: callers must
  # explicitly scope by organization_id via `.for_organization(id)` or enter
  # platform context via `.for_platform(viewer: super_admin)`.
  module ScopedReadGuard
    def exec_queries(...)
      ensure_authorized_read_scope!
      super
    end

    def pluck(...)
      ensure_authorized_read_scope!
      super
    end

    def calculate(...)
      ensure_authorized_read_scope!
      super
    end

    def exists?(...)
      ensure_authorized_read_scope!
      super
    end

    def empty?
      ensure_authorized_read_scope!
      super
    end

    def any?(...)
      ensure_authorized_read_scope!
      super
    end

    def find_by(...)
      ensure_authorized_read_scope!
      super
    end

    def find_by!(...)
      ensure_authorized_read_scope!
      super
    end

    def find(...)
      ensure_authorized_read_scope!
      super
    end

    def mark_authorized_read_scope!(mode)
      @uda_read_scope_mode = mode
      self
    end

    private

    def ensure_authorized_read_scope!
      case @uda_read_scope_mode
      when :platform
        return
      when :organization
        return if where_values_hash.key?("organization_id") && where_values_hash["organization_id"].present?
      end

      raise UnscopedReadError,
        "UserDailyActivity reads must use .for_organization(organization_id) or .for_platform(viewer: super_admin)"
    end
  end

  belongs_to :user
  belongs_to :organization

  validates :activity_date, presence: true
  validates :role_group, inclusion: { in: ROLE_GROUPS }
  validates :area, presence: true, length: { maximum: 120 }
  validates :hit_count, numericality: { only_integer: true, greater_than: 0 }
  validates :last_seen_at, presence: true
  validate :user_belongs_to_organization

  def self.relation
    super.extending(ScopedReadGuard)
  end

  def self.find(*)
    raise UnscopedReadError,
      "UserDailyActivity reads must use .for_organization(organization_id) or .for_platform(viewer: super_admin)"
  end

  def self.find_by(*)
    raise UnscopedReadError,
      "UserDailyActivity reads must use .for_organization(organization_id) or .for_platform(viewer: super_admin)"
  end

  def self.find_by!(*)
    raise UnscopedReadError,
      "UserDailyActivity reads must use .for_organization(organization_id) or .for_platform(viewer: super_admin)"
  end

  def self.for_organization(organization_id)
    org_id = Integer(organization_id, exception: false)
    raise ArgumentError, "organization_id must be a positive integer" unless org_id&.positive?

    where(organization_id: org_id).mark_authorized_read_scope!(:organization)
  end

  def self.for_platform(viewer: nil, system: false)
    authorized = viewer&.super_admin? || (system && TenantScope.current&.mode == "system")
    unless authorized
      raise UnauthorizedScopeError,
        "Platform-wide UserDailyActivity reads require a super_admin viewer or active TenantScope.as_system"
    end

    all.mark_authorized_read_scope!(:platform)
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

  def reload(options = nil)
    if organization_id.present?
      fresh = self.class.for_organization(organization_id).find(id)
      @attributes = fresh.instance_variable_get(:@attributes)
      @new_record = false
      clear_changes_information
      self
    else
      super
    end
  end

  private

  def user_belongs_to_organization
    return if user.blank? || organization_id.blank?
    return if user.organization_id == organization_id

    errors.add(:organization, "must match the user's organization")
  end
end
