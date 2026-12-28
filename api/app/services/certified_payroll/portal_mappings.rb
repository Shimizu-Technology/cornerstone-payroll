# frozen_string_literal: true

require "digest"

module CertifiedPayroll
  # Every write to a project's portal mappings (docs/certified-payroll/
  # BUILD_PLAN.md CP-2.2). A write takes the canonical lock chain
  # (Organization -> Company -> the open payroll.certified_payroll and
  # payroll.certified_payroll.portal_exports switches FOR SHARE), re-checks
  # that both are open and entitled, then saves and audits in the same
  # transaction.
  #
  # Personal details (SR-14): include_pii is off unless someone who already
  # may see full identity documents (PII_CAPABILITY, the Form I-9
  # verification roles: platform, organization and company admins, never a
  # manager or a delegated accountant) turns it on and confirms the privacy
  # notice. The check is made under the lock against the re-read actor. The
  # mapping records who and when. The audit entries hold field names, the
  # short codes and SHA-256 digests of the code maps, never worker data.
  module PortalMappings
    KEY = ModuleSwitch::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY
    OFF_MESSAGE = "Certified payroll portal exports are turned off for this company."
    AUDIT_PREFIX = "certified_payroll_portal_mapping"
    SCALAR_ATTRIBUTES = %i[portal_project_code portal_contractor_id max_rows_per_file].freeze
    MAP_ATTRIBUTES = %w[classification_mappings deduction_mappings].freeze
    # Stricter than editing a mapping (client configuration, which managers and
    # delegated accountants hold): full SSNs and home addresses leave the app.
    PII_CAPABILITY = :manage_i9_verification
    PII_FORBIDDEN_MESSAGE = "Only an admin can include personal details such as SSNs and addresses in an export."
    MAX_ID = (2**63) - 1
    PII_ACKNOWLEDGE_MESSAGE = "Confirm the privacy notice to include personal details in this export."
    STALE_MESSAGE = "These export settings changed since you opened them. Reload them and try again."

    class Off < StandardError; end
    class Forbidden < StandardError; end

    module_function

    # Both switches open, under lock. Raises ModuleSwitch::Off when certified payroll itself is off, Off when only
    # portal exports are.
    def with_open_switches!(company, revalidate: nil)
      Current.prevent_view_as_side_effects!
      ModuleSwitch.with_open_locks(company, [ Setup::KEY, KEY ], company_lock: "FOR NO KEY UPDATE") do |locked|
        locked_actor = revalidate&.call
        activations = locked.fetch(:activations)
        raise ModuleSwitch::Off, Setup::OFF_MESSAGE unless activations[Setup::KEY]
        raise Off, OFF_MESSAGE unless activations[KEY]

        locked_company = locked.fetch(:company)
        PlatformEntitlements.require_switch!(locked_company, Setup::KEY)
        PlatformEntitlements.require_switch!(locked_company, KEY)
        yield locked_company, activations[KEY], locked_actor
      end
    end

    def create!(project:, portal_type:, actor:, attrs:, revalidate: nil)
      attrs = Setup.normalize(attrs)
      portal_type = portal_type.to_s
      with_open_switches!(project.company, revalidate: revalidate) do |locked, switch, locked_actor|
        project = locked_project!(locked, project.id)
        raise Setup::Invalid, "Choose a portal type." unless CertifiedPayrollPortalMapping::PORTAL_TYPES.include?(portal_type)
        PortalFormats.current!(portal_type)

        mapping = CertifiedPayrollPortalMapping.new(company: locked, project: project, portal_type: portal_type, created_by: actor,
          updated_by: actor)
        assign!(mapping, locked, attrs)
        apply_pii!(mapping, attrs, actor, locked_actor)
        persist!(mapping)
        audit!(locked, actor, switch, "#{AUDIT_PREFIX}#create", mapping, mapping.saved_changes)
        mapping
      end
    end

    def update!(mapping:, actor:, attrs:, expected_lock_version:, revalidate: nil)
      attrs = Setup.normalize(attrs)
      with_open_switches!(mapping.company, revalidate: revalidate) do |locked, switch, locked_actor|
        project = locked_project!(locked, mapping.project_id)
        mapping = CertifiedPayrollPortalMapping.where(company_id: locked.id, project_id: project.id).lock.find(mapping.id)
        raise Setup::Conflict, STALE_MESSAGE unless expected_lock_version.to_s == mapping.lock_version.to_s

        assign!(mapping, locked, attrs)
        apply_pii!(mapping, attrs, actor, locked_actor)
        mapping.updated_by = actor
        persist!(mapping)
        audit!(locked, actor, switch, "#{AUDIT_PREFIX}#update", mapping, mapping.saved_changes)
        mapping
      end
    end

    def locked_project!(company, project_id)
      project = CertifiedPayrollProject.where(company_id: company.id).lock("FOR SHARE").find(project_id)
      raise Setup::Invalid, "Restore this project before changing its export settings." if project.archived?

      project
    end

    def assign!(mapping, company, attrs)
      SCALAR_ATTRIBUTES.each do |attribute|
        next unless attrs.key?(attribute)

        value = attrs[attribute]
        mapping[attribute] = attribute == :max_rows_per_file ? value : value.to_s.strip.presence
      end
      mapping.classification_mappings = classification_map(company, attrs[:classification_mappings]) if attrs.key?(:classification_mappings)
      mapping.deduction_mappings = deduction_map(attrs[:deduction_mappings]) if attrs.key?(:deduction_mappings)
    end

    # { "<id>" => { portal_craft:, portal_classification: } }, blanks dropped; every id must be this company's.
    def classification_map(company, raw)
      source = hash_of(raw, "Classification codes")
      map = source.each_with_object({}) do |(id, entry), result|
        raise Setup::Invalid, "Classification codes must name a classification." unless id.to_s.match?(/\A\d+\z/) && entry.is_a?(Hash)

        number = Integer(id.to_s, 10)
        raise Setup::Invalid, "One of the classifications isn't set up for this company." unless number.between?(1, MAX_ID)

        entry = entry.to_h.stringify_keys
        craft = entry["portal_craft"].to_s.strip
        classification = entry["portal_classification"].to_s.strip
        next if craft.empty? && classification.empty?
        raise Setup::Invalid, "Enter the portal craft for every classification you map." if craft.empty?

        result[number.to_s] = { "portal_craft" => craft, "portal_classification" => classification.presence }.compact
      end
      known = CertifiedPayrollClassification.where(company_id: company.id, id: map.keys.map(&:to_i)).pluck(:id).map(&:to_s)
      raise Setup::Invalid, "One of the classifications isn't set up for this company." unless (map.keys - known).empty?

      map.sort.to_h
    end

    # { "<deduction label>" => "<portal code>" }, blanks dropped.
    def deduction_map(raw)
      hash_of(raw, "Deduction codes").each_with_object({}) do |(label, code), result|
        label = label.to_s.strip
        code = code.to_s.strip
        next if label.empty? || code.empty?

        result[label] = code
      end.sort.to_h
    end

    def hash_of(raw, name)
      raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
      return {} if raw.nil? || raw == ""
      raise Setup::Invalid, "#{name} must be a list of pairs." unless raw.is_a?(Hash)

      raw
    end

    # Whether this user may turn on personal details. Callers without a
    # request (revalidate) get the actor re-read from the database.
    def can_include_pii?(user)
      StaffRolePolicy.allowed?(user, PII_CAPABILITY) && user.payroll_access_allowed?
    end

    def apply_pii!(mapping, attrs, actor, locked_actor)
      return unless attrs.key?(:include_pii)

      wanted = ActiveModel::Type::Boolean.new.cast(attrs[:include_pii]) == true
      return if wanted == mapping.include_pii

      if wanted
        checked = locked_actor || User.lock.find_by(id: actor&.id)
        raise Forbidden, PII_FORBIDDEN_MESSAGE unless checked && can_include_pii?(checked)
        raise Setup::Invalid, PII_ACKNOWLEDGE_MESSAGE unless ActiveModel::Type::Boolean.new.cast(attrs[:pii_acknowledged]) == true
        raise Setup::Invalid, "This portal format can't include personal details." unless PortalFormats.current!(mapping.portal_type).pii_opt_in

        mapping.assign_attributes(include_pii: true, pii_opted_in_at: Time.current, pii_opted_in_by: actor)
      else
        mapping.assign_attributes(include_pii: false, pii_opted_in_at: nil, pii_opted_in_by: nil)
      end
    end

    def persist!(mapping)
      mapping.save!
    rescue ActiveRecord::RecordInvalid => error
      raise Setup::Invalid.new(error.record.errors.full_messages.to_sentence, details: error.record.errors.to_hash)
    rescue ActiveRecord::RecordNotUnique
      raise Setup::Conflict, "This project already has export settings for that portal. Reload and try again."
    rescue ActiveRecord::StaleObjectError
      raise Setup::Conflict, STALE_MESSAGE
    end

    def map_digest(value)
      Digest::SHA256.hexdigest(JSON.generate(value || {}))
    end

    # Changed field names; scalar values before and after; the code maps as digests only.
    def audit!(company, actor, switch, action, mapping, changes)
      changes = changes.except("updated_at", "created_at", "lock_version", "id")
      metadata = {
        changed_fields: changes.keys.sort, portal_type: mapping.portal_type, project_id: mapping.project_id,
        before_values: changes.except(*MAP_ATTRIBUTES).transform_values(&:first),
        after_values: changes.except(*MAP_ATTRIBUTES).transform_values(&:last),
        classification_mappings_sha256: map_digest(mapping.classification_mappings),
        deduction_mappings_sha256: map_digest(mapping.deduction_mappings),
        classification_mappings_count: mapping.classification_mappings.size, deduction_mappings_count: mapping.deduction_mappings.size,
        include_pii: mapping.include_pii, module_switch_id: switch.id
      }
      if changes.key?("include_pii")
        metadata[:pii_change] = mapping.include_pii ? "opted_in" : "opted_out"
      end
      AuditLog.record!(
        user: actor, company_id: company.id, organization_id: company.organization_id, action: action,
        record_type: mapping.class.name, record_id: mapping.id, subject_name: "#{mapping.project.code} #{PortalFormats::PORTAL_LABELS.fetch(mapping.portal_type)}",
        event_category: changes.key?("include_pii") ? "compliance" : "activity", metadata: metadata
      )
    end

    # The page's view of a mapping; codes only, no worker data.
    def json(mapping)
      {
        id: mapping.id, project_id: mapping.project_id, portal_type: mapping.portal_type,
        portal_label: PortalFormats::PORTAL_LABELS.fetch(mapping.portal_type), format_key: PortalFormats::CURRENT[mapping.portal_type],
        portal_project_code: mapping.portal_project_code, portal_contractor_id: mapping.portal_contractor_id,
        max_rows_per_file: mapping.max_rows_per_file, classification_mappings: mapping.classification_mappings,
        deduction_mappings: mapping.deduction_mappings, include_pii: mapping.include_pii,
        pii_opted_in_at: mapping.pii_opted_in_at&.iso8601, pii_opted_in_by_name: mapping.pii_opted_in_by&.name,
        lock_version: mapping.lock_version, updated_at: mapping.updated_at.iso8601
      }
    end

    # Distinct "Other" deduction labels on the project's live reports, read in
    # Postgres so no snapshot is loaded into Ruby. The jsonb_typeof guards skip
    # any snapshot, worker or item that isn't the expected shape.
    def snapshot_deduction_labels(project)
      reports = CertifiedPayrollReport.where(company_id: project.company_id, project_id: project.id).live
      sql = <<~SQL.squish
        SELECT DISTINCT item ->> 'label' AS label
        FROM (#{reports.select(:calculation_snapshot).to_sql}) AS reports
        CROSS JOIN LATERAL jsonb_array_elements(
          CASE WHEN jsonb_typeof(reports.calculation_snapshot -> 'workers') = 'array'
               THEN reports.calculation_snapshot -> 'workers' ELSE '[]'::jsonb END
        ) AS worker
        CROSS JOIN LATERAL jsonb_array_elements(
          CASE WHEN jsonb_typeof(worker) = 'object'
                AND jsonb_typeof(worker -> 'all_work' -> 'deductions' -> 'other') = 'array'
               THEN worker -> 'all_work' -> 'deductions' -> 'other' ELSE '[]'::jsonb END
        ) AS item
        WHERE jsonb_typeof(item) = 'object' AND jsonb_typeof(item -> 'label') = 'string'
      SQL
      CertifiedPayrollReport.connection.select_values(sql)
    end

    # What the setup screen offers: each portal and whether it can export yet, the company's classifications and the
    # deduction names a report of this project can carry (deduction types, the fixed retirement lines, the unitemized
    # remainder, and any label already on one of the project's reports).
    def options(project)
      labels = DeductionType.where(company_id: project.company_id).active.where.not(category: "employer_contribution").pluck(:name)
      labels += [ "Retirement", "Roth retirement", "Other deductions" ]
      labels += snapshot_deduction_labels(project)
      {
        portals: PortalFormats.portal_types.map do |type|
          format_key = PortalFormats::CURRENT[type]
          { portal_type: type, label: PortalFormats::PORTAL_LABELS.fetch(type), available: format_key.present?, format_key: format_key,
            pii_opt_in: format_key ? PortalFormats.fetch(format_key).pii_opt_in : false,
            unavailable_reason: format_key ? nil : format(PortalFormats::UNAVAILABLE_MESSAGE, portal: PortalFormats::PORTAL_LABELS.fetch(type)) }
        end,
        classifications: CertifiedPayrollClassification.where(company_id: project.company_id).order(:code, :id)
          .map { |row| { id: row.id, code: row.code, name: row.name, status: row.status } },
        deduction_labels: labels.map(&:strip).compact_blank.uniq.sort,
        default_max_rows_per_file: CertifiedPayrollPortalMapping::DEFAULT_MAX_ROWS_PER_FILE,
        max_rows_per_file_limit: CertifiedPayrollPortalMapping::MAX_ROWS_PER_FILE_LIMIT
      }
    end
  end
end
