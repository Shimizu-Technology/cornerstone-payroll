# frozen_string_literal: true

# The employee app's branding and Help contacts for the selected company.
# Shared by Cornerstone staff (admin namespace, client administration for the
# company) and the client's own users (client namespace, access to the
# company). Each includer defines `revalidate_settings_write_access!`, which
# runs inside the company lock.
#
# Every change commits with its audit row. Help contacts are never part of the
# public tenant branding response.
module EmployeeAppSettingsActions
  extend ActiveSupport::Concern

  class AuditWriteFailed < StandardError; end

  BRANDING_FIELDS = %w[display_name app_name primary_color accent_color show_main_phone].freeze
  HELP_CONTACT_FIELDS = %w[name role phone email text_ok].freeze

  included do
    before_action :reject_closed_practice_copy, except: %i[show logo]
    rescue_from AuditWriteFailed do
      render json: { error: "Your changes weren't saved because the change history couldn't be written. Try again." }, status: :internal_server_error
    end
  end

  def show
    render json: { data: settings_payload }
  end

  # PATCH branding: display name, Home Screen name, colors and the main-phone
  # switch. Blank text and colors clear the value. When primary_color changes
  # on a company with an uploaded logo, maskable_512 is regenerated so the
  # Android adaptive icon keeps matching the brand background. Source logo
  # digest and target color are re-checked together under the company lock so
  # a concurrent upload/backfill or unreadable original never publishes a
  # mismatched maskable icon.
  def update_branding
    attributes = params.require(:branding).permit(*BRANDING_FIELDS).to_h
    skip_default_audit_log!
    errors = nil
    storage = nil
    committed = false
    missing_original_error = false

    TenantLogoStorageService::MAX_COLOR_RACE_ATTEMPTS.times do |attempt|
      current_company.reload if attempt.positive?
      staged = nil
      staged_keys = []
      replaced_keys = []
      adopted = false
      needs_retry = false
      regeneration_failed = false
      snapshot_logo_key = current_company.brand_logo_storage_key.presence
      snapshot_logo_sha = current_company.brand_logo_sha256.presence

      prepared_branding = apply_branding_attributes(current_company.branding, attributes)
      valid_primary_input = prepared_branding["primary_color"].nil? ||
        TenantSubdomainRegistry.hex_color(prepared_branding["primary_color"]).present?
      target_bg = TenantSubdomainRegistry.hex_color(prepared_branding["primary_color"])&.downcase ||
        EmployeeEmails::Brand::FALLBACK_COLOR

      if valid_primary_input &&
          snapshot_logo_key.present? &&
          current_company.brand_logo_variants_ready? &&
          target_bg != current_company.brand_logo_maskable_bg
        storage ||= TenantLogoStorageService.new
        staged = if current_company.brand_logo_variants_current_version?
          storage.regenerate_maskable!(company: current_company, background_color: target_bg)
        else
          storage.regenerate_variants!(company: current_company, background_color: target_bg)
        end
        if staged.nil?
          regeneration_failed = true
        else
          staged_keys = staged[:keys] || [ staged[:key] ]
        end
      end

      begin
        current_company.with_lock do
          revalidate_settings_write_access!
          before = branding_values(current_company)
          branding = apply_branding_attributes(current_company.branding, attributes)
          committed_primary = branding["primary_color"]
          committed_valid_primary = committed_primary.nil? || TenantSubdomainRegistry.hex_color(committed_primary).present?
          committed_target_bg = TenantSubdomainRegistry.hex_color(committed_primary)&.downcase ||
            EmployeeEmails::Brand::FALLBACK_COLOR

          current_company.branding = branding
          if committed_valid_primary &&
              current_company.brand_logo_variants_ready? &&
              committed_target_bg != current_company.brand_logo_maskable_bg
            source_unchanged = current_company.brand_logo_storage_key == snapshot_logo_key &&
              current_company.brand_logo_sha256 == snapshot_logo_sha

            if regeneration_failed && source_unchanged
              missing_original_error = true
              raise ActiveRecord::Rollback
            end

            requires_full_set = !current_company.brand_logo_variants_current_version?
            staged_matches = staged.present? &&
              staged[:source_key] == current_company.brand_logo_storage_key &&
              staged[:source_sha] == current_company.brand_logo_sha256 &&
              staged[:background_color] == committed_target_bg &&
              staged[:version] == Company::BRAND_LOGO_VARIANT_VERSION &&
              (!requires_full_set || staged[:full_set])
            unless staged_matches
              needs_retry = true
              raise ActiveRecord::Rollback
            end

            if staged[:full_set]
              replaced_keys = current_company.brand_logo_variant_keys
              current_company.brand_logo_variants = staged[:variants]
            else
              replaced_keys = [ current_company.brand_logo_variants["maskable_512"] ].compact
              current_company.brand_logo_variants = current_company.brand_logo_variants.merge(
                "version" => staged[:version],
                "maskable_512" => staged[:key],
                "maskable_bg" => staged[:background_color]
              )
            end
          end

          unless current_company.save
            errors = current_company.errors.full_messages
            raise ActiveRecord::Rollback
          end
          record_settings_audit!("employee_app_settings#update_branding", before, branding_values(current_company))
          staged_maskable_key = staged && (staged[:full_set] ? staged[:variants]["maskable_512"] : staged[:key])
          adopted = staged_maskable_key.present? && current_company.brand_logo_variants["maskable_512"] == staged_maskable_key
          committed = true
        end
      ensure
        staged_keys.each { |key| storage&.delete_object(key) } if staged_keys.any? && !adopted
      end

      if adopted && replaced_keys.any?
        (replaced_keys - staged_keys).each { |key| storage.delete_object(key) }
      end

      break if committed || errors || missing_original_error || !needs_retry
    end

    if missing_original_error
      return render json: {
        error: "Couldn't update the app icon for the new brand color because the uploaded logo couldn't be read. Re-upload the logo and try again."
      }, status: :unprocessable_entity
    end
    return render json: { error: "Check the branding fields", details: errors }, status: :unprocessable_entity if errors
    return render json: { error: "Your logo changed while saving branding. Try saving again." }, status: :conflict unless committed

    render json: { data: settings_payload }
  rescue TenantLogoStorageService::InvalidLogo => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # POST logo (multipart `file`): replaces the logo and its generated icon
  # variants. Every upload has its own storage prefix, so this request only
  # ever deletes the exact objects it replaced, after the change commits, or
  # its own objects if the save fails. If primary_color changes concurrently
  # before the row lock is acquired, maskable_512 is regenerated for the saved
  # color before committing.
  def upload_logo
    skip_default_audit_log!
    storage = TenantLogoStorageService.new
    bytes, content_type = storage.clean(params[:file])
    stored = storage.store_cleaned!(
      company: current_company,
      bytes: bytes,
      content_type: content_type,
      background_color: current_company.brand_maskable_background_color
    )
    previous_key = nil
    previous_variants = nil
    committed = false
    begin
      TenantLogoStorageService::MAX_COLOR_RACE_ATTEMPTS.times do |attempt|
        retry_bg = nil
        current_company.with_lock do
          revalidate_settings_write_access!
          actual_bg = current_company.brand_maskable_background_color
          if actual_bg != stored[:brand_logo_variants]["maskable_bg"]
            retry_bg = actual_bg
            raise ActiveRecord::Rollback
          end

          before = logo_values(current_company)
          previous_key = current_company.brand_logo_storage_key
          previous_variants = current_company.brand_logo_variants
          current_company.update!(stored)
          record_settings_audit!("employee_app_settings#upload_logo", before, logo_values(current_company))
          committed = true
        end

        break if committed || retry_bg.nil? || attempt + 1 >= TenantLogoStorageService::MAX_COLOR_RACE_ATTEMPTS

        stale_maskable_key = stored[:brand_logo_variants]["maskable_512"]
        regenerated = storage.upload_maskable_from_bytes!(
          storage_key: stored[:brand_logo_storage_key],
          bytes: bytes,
          background_color: retry_bg,
          version: stored[:brand_logo_variants].fetch("version")
        )
        stored = stored.merge(
          brand_logo_variants: stored[:brand_logo_variants].merge(
            "maskable_512" => regenerated[:key],
            "maskable_bg" => regenerated[:background_color]
          )
        )
        storage.delete_object(stale_maskable_key) if stale_maskable_key.present? && stale_maskable_key != regenerated[:key]
      end
    ensure
      storage.delete_logo_objects(stored[:brand_logo_storage_key], stored[:brand_logo_variants]) unless committed
    end
    unless committed
      return render json: { error: "Your brand color changed while the logo was uploading. Try uploading again." }, status: :conflict
    end
    storage.delete_logo_objects(previous_key, previous_variants) if previous_key

    render json: { data: settings_payload }
  rescue TenantLogoStorageService::InvalidLogo => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def remove_logo
    skip_default_audit_log!
    previous_key = nil
    previous_variants = nil
    current_company.with_lock do
      revalidate_settings_write_access!
      before = logo_values(current_company)
      previous_key = current_company.brand_logo_storage_key
      previous_variants = current_company.brand_logo_variants
      branding = current_company.branding.is_a?(Hash) ? current_company.branding.except("logo_url") : {}
      current_company.update!(brand_logo_storage_key: nil, brand_logo_content_type: nil, brand_logo_sha256: nil,
                              brand_logo_byte_size: nil, brand_logo_variants: {}, branding: branding,
                              brand_logo_scan_status: "not_scanned")
      record_settings_audit!("employee_app_settings#remove_logo", before, logo_values(current_company))
    end
    TenantLogoStorageService.new.delete_logo_objects(previous_key, previous_variants) if previous_key

    render json: { data: settings_payload }
  end

  # GET logo: the stored logo (or one of its generated PNG icon variants via
  # ?variant=...) for the settings preview and client portal brand area, before
  # the subdomain is on. Signed-in and company-scoped, unlike the public route.
  def logo
    # A logo isn't a document; viewing the preview isn't audited.
    skip_default_audit_log!
    variant = params[:variant].presence
    if variant.present?
      return head :not_found unless Company::BRAND_LOGO_VARIANTS.include?(variant)

      bytes = TenantLogoStorageService.new.download_variant(current_company, variant)
      content_type = "image/png"
    else
      bytes = current_company.brand_logo_storage_key && TenantLogoStorageService.new.download(current_company)
      content_type = current_company.brand_logo_content_type
    end
    return head :not_found unless bytes

    response.headers["Cache-Control"] = "private, no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Content-Security-Policy"] = "default-src 'none'; style-src 'unsafe-inline'; sandbox"
    send_data bytes, type: content_type, disposition: "inline"
  end

  # PUT help_contacts: replaces the whole list, in the order given.
  def update_help_contacts
    raw = params.fetch(:help_contacts, [])
    raw = [] if raw.blank?
    unless raw.is_a?(Array) && raw.all? { |entry| entry.is_a?(ActionController::Parameters) }
      return render json: { error: "Send help_contacts as a list" }, status: :unprocessable_entity
    end
    if raw.size > CompanyHelpContact::MAX_CONTACTS
      return render json: { error: "Add up to #{CompanyHelpContact::MAX_CONTACTS} Help contacts" }, status: :unprocessable_entity
    end

    entries = raw.map { |entry| entry.permit(*HELP_CONTACT_FIELDS).to_h }
    skip_default_audit_log!
    errors = nil
    current_company.with_lock do
      revalidate_settings_write_access!
      before = help_contact_values(current_company)
      current_company.help_contacts.delete_all
      contacts = entries.each_with_index.map do |entry, index|
        current_company.help_contacts.build(entry.merge("position" => index + 1, "text_ok" => ActiveModel::Type::Boolean.new.cast(entry["text_ok"]) || false))
      end
      invalid = contacts.each_with_index.reject { |contact, _| contact.valid? }
      if invalid.any?
        errors = invalid.to_h { |contact, index| [ index, contact.errors.full_messages ] }
        raise ActiveRecord::Rollback
      end
      contacts.each(&:save!)
      current_company.help_contacts.reset
      record_settings_audit!("employee_app_settings#update_help_contacts", before, help_contact_values(current_company))
    end
    if errors
      current_company.help_contacts.reset
      return render json: { error: "Check the Help contacts", details: { help_contacts: errors } }, status: :unprocessable_entity
    end

    render json: { data: settings_payload }
  end

  private

  def reject_closed_practice_copy
    return unless current_company&.test_workspace_read_only?

    render json: { error: "This practice copy is read-only. Your changes were not saved." }, status: :forbidden
  end

  def apply_branding_attributes(existing_branding, attributes)
    branding = existing_branding.is_a?(Hash) ? existing_branding.stringify_keys : {}
    attributes.each do |key, value|
      normalized = normalize_branding_value(key, value)
      normalized.nil? ? branding.delete(key) : branding[key] = normalized
    end
    branding
  end

  def normalize_branding_value(key, value)
    case key
    when "show_main_phone"
      # Shown unless turned off; store only the "off" choice.
      ActiveModel::Type::Boolean.new.cast(value) == false ? false : nil
    when "primary_color", "accent_color"
      value.to_s.strip.downcase.presence
    else
      value.to_s.squish.presence
    end
  end

  def branding_values(company)
    values = company.branding.is_a?(Hash) ? company.branding.stringify_keys : {}
    values.slice(*BRANDING_FIELDS, "logo_url")
  end

  # Includes a legacy external logo URL, so removing one is audited too.
  def logo_values(company)
    branding = company.branding.is_a?(Hash) ? company.branding.stringify_keys : {}
    { "logo_sha256" => company.brand_logo_sha256, "logo_content_type" => company.brand_logo_content_type,
      "logo_byte_size" => company.brand_logo_byte_size, "logo_url" => branding["logo_url"] }
  end

  def help_contact_values(company)
    { "help_contacts" => company.help_contacts.reload.map { |contact| contact.as_help_json.stringify_keys } }
  end

  def record_settings_audit!(action, before, after)
    changed = (before.keys | after.keys).select { |key| before[key] != after[key] }
    return if changed.empty?

    AuditLog.record!(
      user: current_user,
      company_id: current_company.id,
      action: action,
      record_type: "companies",
      record_id: current_company.id,
      subject_name: current_company.name,
      metadata: {
        changed_fields: changed,
        before_values: before.slice(*changed),
        after_values: after.slice(*changed)
      },
      ip_address: request.remote_ip,
      user_agent: request.user_agent
    )
  rescue StandardError => e
    Rails.logger.error("[EmployeeAppSettings] Audit log failed; rolling back #{action}: #{e.class}")
    raise AuditWriteFailed, e.message
  end

  def settings_payload
    company = current_company
    branding = company.branding.is_a?(Hash) ? company.branding.stringify_keys : {}
    contacts = company.help_contacts.to_a
    {
      company_id: company.id,
      company_name: company.name,
      branding: {
        display_name: branding["display_name"],
        app_name: branding["app_name"],
        primary_color: branding["primary_color"],
        accent_color: branding["accent_color"],
        show_main_phone: branding["show_main_phone"] != false,
        logo: (company.brand_logo_digest && {
          content_type: company.brand_logo_content_type,
          byte_size: company.brand_logo_byte_size,
          digest: company.brand_logo_digest,
          variants_ready: company.brand_logo_variants_ready?,
          maskable_bg: company.brand_logo_maskable_bg
        }),
        external_logo_url: TenantSubdomainRegistry.https_url(branding["logo_url"])
      },
      main_phone: company.phone.to_s.strip.presence,
      # How paper W-2s reach employees (M4-5); only Cornerstone staff change it.
      w2_delivery: company.w2_delivery,
      subdomain: {
        slug: company.subdomain_slug,
        host: company.subdomain_slug && TenantSubdomainRegistry.tenant_host(company.subdomain_slug),
        # nil while the address is off, false until it opens the employee app.
        ready: EmployeeLinks::AppUrl.address_ready(company)
      },
      help_contacts: contacts.map(&:as_help_json),
      max_help_contacts: CompanyHelpContact::MAX_CONTACTS,
      logo_limits: { max_bytes: TenantLogoStorageService::MAX_BYTES, content_types: Company::BRAND_LOGO_EXTENSIONS.keys }
    }
  end
end
