# frozen_string_literal: true

module ReleaseNotes
  # Formats visible ReleaseNote records for the signed-in "What's new" read API,
  # and full authoring records + gate option catalogs for the admin API.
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
      "approve_release_notes" => "Platform administrators",
      "manage_organization" => "Firm administrators",
      "manage_organization_modules" => "Firm administrators",
      "manage_release_notes" => "Firm administrators",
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

    def self.admin_json(note)
      new(note, unread: false).admin_json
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

    def self.gate_options
      {
        module_switch_keys: ReleaseNote::ALLOWED_MODULE_SWITCH_KEYS.map do |key|
          {
            key: key,
            label: switch_label(key)
          }
        end,
        platform_module_keys: ReleaseNote::ALLOWED_PLATFORM_MODULE_KEYS.map do |key|
          {
            key: key,
            label: PlatformModuleCatalog::MODULES.dig(key, :label) || key
          }
        end,
        required_capabilities: ReleaseNote::ALLOWED_CAPABILITIES.map do |key|
          audience_label = CAPABILITY_AUDIENCE_LABELS[key] || "Firm staff"
          {
            key: key,
            label: CAPABILITY_AUDIENCE_LABELS[key] ? "#{key.humanize} (#{CAPABILITY_AUDIENCE_LABELS[key]})" : key.humanize,
            audience_label: audience_label
          }
        end
      }
    end

    def self.switch_label(key)
      ModuleSwitch::LABELS[key] ||
        OrganizationModuleSwitchService::LABELS[key] ||
        EXTRA_SWITCH_LABELS[key] ||
        key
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
        screenshots: serialize_screenshots(url_prefix: "/api/v1/release_notes/#{@note.id}/screenshots")
      }
    end

    def admin_json
      {
        id: @note.id,
        external_key: @note.external_key,
        title: @note.title,
        what_changed: @note.what_changed,
        why: @note.why,
        where_label: @note.where_label,
        where_path: @note.where_path,
        who_it_affects: @note.who_it_affects,
        resolved_who_it_affects: who_it_affects_label,
        audience: @note.audience,
        category: @note.category,
        released_on: @note.released_on&.iso8601,
        status: @note.status,
        published_at: @note.published_at&.iso8601,
        approved_at: @note.approved_at&.iso8601,
        approved_by_id: @note.approved_by_id,
        approved_by_name: @note.approved_by&.name,
        created_by_name: @note.created_by&.name,
        updated_by_name: @note.updated_by&.name,
        published_by_name: @note.published_by&.name,
        module_switch_key: @note.module_switch_key,
        platform_module_key: @note.platform_module_key,
        required_capability: @note.required_capability,
        major: @note.major,
        screenshots: serialize_screenshots(url_prefix: "/api/v1/admin/release_notes/#{@note.id}/screenshots", include_admin_fields: true),
        lock_version: @note.lock_version,
        created_at: @note.created_at&.iso8601,
        updated_at: @note.updated_at&.iso8601
      }
    end

    private

    def serialize_screenshots(url_prefix:, include_admin_fields: false)
      records = @note.release_note_screenshots.to_a
      records.map do |screenshot|
        entry = {
          id: screenshot.id,
          caption: screenshot.caption,
          url: "#{url_prefix}/#{screenshot.id}",
          content_type: screenshot.content_type,
          byte_size: screenshot.byte_size,
          width: screenshot.width,
          height: screenshot.height
        }
        if include_admin_fields
          entry[:original_filename] = screenshot.original_filename
          entry[:position] = screenshot.position
        end
        entry
      end
    end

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
        self.class.switch_label(@note.module_switch_key)
      elsif @note.platform_module_key.present?
        PlatformModuleCatalog::MODULES.dig(@note.platform_module_key, :label)
      end
    end
  end
end
