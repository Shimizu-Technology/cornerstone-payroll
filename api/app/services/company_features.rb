# frozen_string_literal: true

# Single read boundary for per-client operating profile settings and feature flags.
# In M3-5a (dual-read), existing callers keep reading legacy columns while new code
# and parity checks read through CompanyFeatures.for(company, on:).
class CompanyFeatures
  # Forthcoming switches the Employee app switch can't turn on: they read as
  # off at read time, as ClientOperatingProfile also refuses to store them on.
  LOCKED_OFF = (OperatingProfileCatalog::M4_TO_M6_TOGGLE_IDS - OperatingProfileCatalog::EMPLOYEE_APP_SWITCH_IDS).freeze

  attr_reader :company, :as_of, :profile

  def self.with_cache
    previous = Current.company_features_cache
    Current.company_features_cache = {}
    yield
  ensure
    Current.company_features_cache = previous
  end

  def self.without_cache
    previous = Current.company_features_cache
    Current.company_features_cache = nil
    yield
  ensure
    Current.company_features_cache = previous
  end

  def self.for(company, on: PayrollBusinessClock.today, retire_windows: true)
    raise ArgumentError, "company is required" unless company.is_a?(Company)

    date = (on || PayrollBusinessClock.today).to_date
    cache = Current.company_features_cache
    if cache && company.persisted?
      key = [ company.id, date, retire_windows ]
      return cache[key] if cache.key?(key)

      persisted = ClientOperatingProfile.for_date(company.id, date)
      resolved = persisted || ClientOperatingProfiles::LegacyProfileBuilder.build(company, effective_on: date)
      return cache[key] = new(company: company, profile: resolved, as_of: date, retire_windows: retire_windows)
    end

    persisted = ClientOperatingProfile.for_date(company.id, date)
    resolved = persisted || ClientOperatingProfiles::LegacyProfileBuilder.build(company, effective_on: date)
    new(company: company, profile: resolved, as_of: date, retire_windows: retire_windows)
  end

  def initialize(company:, profile:, as_of:, retire_windows: true)
    @company = company
    @profile = profile
    @as_of = as_of
    @retire_windows = retire_windows
  end

  def persisted?
    profile.persisted?
  end

  def effective_on
    profile.effective_on
  end

  def ends_on
    profile.ends_on
  end

  def version
    profile.version
  end

  def offering
    profile.offering
  end

  def hours_source
    profile.hours_source
  end

  def connected_app?
    hours_source == "connected_app"
  end

  def intake_adapter
    profile.intake_adapter
  end

  def intake_adapter?(key)
    hours_source == "intake_adapter" && intake_adapter == key.to_s
  end

  def intake_required_sources
    return [] unless hours_source == "intake_adapter" && intake_adapter.present?

    configured = option("intake.required_sources")
    return PayrollIntake::SourceCompleteness.default_required_roles(intake_adapter) if configured.nil?

    Array(configured).map(&:to_s)
  end

  def tips_default
    option("tips.default")
  end

  def overtime_mode
    option("overtime.mode")
  end

  def workweek_alignment
    option("workweek.alignment")
  end

  def client_portal?
    profile.client_portal_enabled == true
  end
  alias_method :client_portal_enabled?, :client_portal?

  def employee_lifecycle_mode
    return "approval_first" unless client_portal_enabled?
    return "approval_first" if LOCKED_OFF.include?("client_portal.employee_lifecycle_mode")
    return "approval_first" unless option("client_portal.employee_lifecycle_mode") == "client_managed"
    return "approval_first" unless profile.persisted? && profile.lifecycle_mode_activated_at.present?

    "client_managed"
  end

  def client_managed_employee_lifecycle?
    employee_lifecycle_mode == "client_managed"
  end

  # Deprecated: superseded by client_portal.employee_lifecycle_mode once unlocked.
  def review_first?(field_group)
    group = field_group.to_s
    return true if OperatingProfileCatalog::ALWAYS_REVIEWED_GROUPS.include?(group)
    unless OperatingProfileCatalog::CONFIGURABLE_REVIEW_FIRST_GROUPS.include?(group)
      raise ArgumentError, "Unknown review_first field group: #{field_group}"
    end

    option("client_portal.review_first.#{group}") == true
  end

  # Read-only history: nothing restricts uploads by this list
  # (OperatingProfileCatalog::RETIRED_FROM_SCREEN_IDS).
  def client_portal_uploaders
    option("client_portal.uploaders")
  end

  # Enforced by ClientDocumentAccess.
  def sensitive_documents_visible?
    option("client_portal.sensitive_documents_visible") == true
  end

  # A practice copy never opens the employee app; a demo company follows its
  # own profile like a live client (demo plan D6), behind the demo gate.
  #
  # M4-9d: a profile flag alone opens nothing. A part is on only while its
  # flag is on AND the Employee app switch's activation for it is unrevoked,
  # so a direct profile write or a future-dated row never skips the
  # readiness checks.
  def employee_portal_enabled?
    return false if company.practice_copy?

    profile.employee_portal_enabled == true && switch_activated?(EmployeeAppSwitch::MASTER)
  end
  alias_method :employee_portal?, :employee_portal_enabled?

  def employee_portal_feature?(feature)
    key = feature.to_s
    unless OperatingProfileCatalog::EMPLOYEE_PORTAL_FEATURES.include?(key)
      raise ArgumentError, "Unknown employee portal feature: #{feature}"
    end
    option_key = "employee_portal.features.#{key}"
    # Bank changes (M4) and the M5 features stay off whatever a row says.
    return false if LOCKED_OFF.include?(option_key)
    return false unless employee_portal_enabled?

    option(option_key) == true && switch_activated?(option_key)
  end

  def employee_stubs_enabled_since
    return unless employee_portal_feature?(:stubs) && persisted?

    enabled_since = effective_on
    ClientOperatingProfile.where(company_id: company.id, effective_on: ...enabled_since)
      .order(effective_on: :desc).each do |previous|
        break unless previous.ends_on == enabled_since - 1.day && previous.employee_portal_enabled &&
          previous.option_value("employee_portal.features.stubs") == true

        enabled_since = previous.effective_on
      end
    enabled_since
  end

  def former_access_years
    option("employee_portal.former_access_years")
  end

  # Phone sign-up and sign-in for employees with no email (default off).
  def phone_sign_in?
    option("employee_portal.phone_sign_in") == true
  end

  def year_end_kind_of_employer
    option("year_end.kind_of_employer")
  end

  def year_end_contact
    {
      name: option("year_end.contact.name"),
      phone: option("year_end.contact.phone"),
      email: option("year_end.contact.email")
    }
  end

  def subdomain_enabled?
    return false if company.practice_copy?

    option("subdomain_enabled") == true && switch_activated?(EmployeeAppSwitch::SUBDOMAIN)
  end

  # Locked until Milestone 6, whatever a row says.
  def time_module_enabled?
    return false if LOCKED_OFF.include?("time_module_enabled")

    option("time_module_enabled") == true
  end

  # Firm-defaultable settings on a version an admin unpinned resolve through
  # the configuration layers (PlatformConfigResolver); every other setting,
  # and every legacy-pinned version, reads the profile as stored.
  def option(key)
    return config_resolver.resolve(key).value if config_resolver.applies?(key)

    profile.option_value(key, on: @as_of)
  end

  def config_resolver
    @config_resolver ||= PlatformConfigResolver.new(company: company, profile: profile, as_of: @as_of)
  end

  def summary
    {
      offering: offering,
      hours_source: hours_source,
      intake_adapter: intake_adapter,
      client_portal_enabled: client_portal_enabled?,
      employee_portal_enabled: employee_portal_enabled?,
      subdomain_enabled: subdomain_enabled?,
      time_module_enabled: time_module_enabled?
    }
  end

  private

  def switch_activated?(part)
    activated_parts.include?(part) && runtime_gate_open?
  end

  def activated_parts
    @activated_parts ||= company.persisted? ? EmployeeAppActivation.open_parts_for(company.id) : []
  end

  # Runtime gate shared by requests, jobs and mail:
  # - Demo companies open only while the database enforces RLS, or in the
  #   shadow state under an in-effect early-access window with a guarded
  #   employee service (checked locally or via its signed answer).
  # - Live companies fail closed in production if runtime RLS enforcement or
  #   global MFA drifts off (WISP G-20).
  def runtime_gate_open?
    return @runtime_gate_open if defined?(@runtime_gate_open)

    @runtime_gate_open = EmployeeAppSwitch::Enforcement.app_open?(company, retire_windows: @retire_windows)
  end
end
