# frozen_string_literal: true

module ReleaseNotes
  # Formats visible ReleaseNote records for the signed-in "What's new" read API.
  # Keeps output plain-language and omits internal switch/capability keys.
  class Presenter
    EXTRA_SWITCH_LABELS = {
      "client_portal_enabled" => "Client Portal",
      "employee_portal_enabled" => "Employee App",
      "subdomain_enabled" => "Company subdomain",
      "employee_portal.features.stubs" => "Employee pay stubs",
      "employee_portal.features.tax_forms" => "Employee tax forms",
      "employee_portal.features.profile_requests" => "Employee profile requests",
      "employee_portal.features.delivery_consent" => "Electronic W-2 delivery",
      "employee_portal.features.w4_requests" => "Employee W-4 updates"
    }.freeze

    CAPABILITY_AUDIENCE_LABELS = {
      "manage_platform" => "Platform administrators",
      "view_deploy_readiness" => "Platform administrators",
      "start_view_as" => "Platform administrators",
      "manage_organization" => "Firm administrators",
      "manage_organization_modules" => "Firm administrators",
      "manage_employee_app_switch" => "Firm administrators",
      "manage_tax_staff_shared_login" => "Firm administrators",
      "view_client_profitability" => "Firm administrators",
      "view_system_activity" => "Firm administrators",
      "manage_i9_verification" => "Firm administrators",
      "manage_client_configuration" => "Staff with access to client configuration",
      "manage_client_administration" => "Staff with access to client administration",
      "manage_client_check_settings" => "Staff with access to client check settings"
    }.freeze

    def self.as_json(note, unread:)
      new(note, unread: unread).as_json
    end

    def self.major_banner_json(note)
      return nil unless note

      {
        id: note.id,
        title: note.title,
        what_changed: note.what_changed,
        released_on: note.released_on&.iso8601,
        category: note.category,
        where_label: note.where_label,
        where_path: note.where_path
      }
    end

    def initialize(note, unread:)
      @note = note
      @unread = unread
    end

    def as_json
      {
        id: @note.id,
        title: @note.title,
        what_changed: @note.what_changed,
        why: @note.why,
        where_label: @note.where_label,
        where_path: @note.where_path,
        who_it_affects: who_it_affects_label,
        audience: @note.audience,
        category: @note.category,
        released_on: @note.released_on&.iso8601,
        published_at: @note.published_at&.iso8601,
        major: @note.major,
        unread: @unread,
        # Private screenshot serving ships in PR B; never expose arbitrary stored URLs here.
        screenshots: []
      }
    end

    private

    def who_it_affects_label
      return @note.who_it_affects if @note.who_it_affects.present?

      base = base_audience_label
      feature = feature_label
      feature ? "#{base} using #{feature}" : base
    end

    def base_audience_label
      case @note.audience
      when "client_portal"
        "Client portal users"
      when "employee"
        "Employees"
      else
        CAPABILITY_AUDIENCE_LABELS[@note.required_capability] || "Firm staff"
      end
    end

    def feature_label
      if @note.module_switch_key.present?
        ModuleSwitch::LABELS[@note.module_switch_key] ||
          OrganizationModuleSwitchService::LABELS[@note.module_switch_key] ||
          EXTRA_SWITCH_LABELS[@note.module_switch_key]
      elsif @note.platform_module_key.present?
        PlatformModuleCatalog::MODULES.dig(@note.platform_module_key, :label)
      end
    end
  end
end
