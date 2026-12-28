# frozen_string_literal: true

module CertifiedPayroll
  # Every write to certified payroll setup: projects, the regime layers on a
  # project, and the company's classifications (docs/certified-payroll/
  # BUILD_PLAN.md CP-0.3). A write takes the canonical lock chain (Organization
  # -> Company -> the open payroll.certified_payroll switch FOR SHARE), then
  # re-checks that the switch is open and the company is entitled, so a
  # concurrent turn-off or entitlement change is either fully visible or waits.
  # Each change writes its audit log row in the same transaction.
  module Setup
    KEY = ModuleSwitch::CERTIFIED_PAYROLL_KEY
    OFF_MESSAGE = "Certified payroll is turned off for this company."

    class Invalid < StandardError
      attr_reader :details

      def initialize(message, details: {})
        super(message)
        @details = details
      end
    end

    class Conflict < StandardError; end

    PROJECT_ATTRIBUTES = %i[
      code name timekeeping_site_id contractor_role contract_number subcontract_number prime_contractor_name
      contracting_agency_name project_location cwhssa_applicable weighted_ot_floor_mode excess_cash_fringe_ot_treatment
      ccpwr_offsets_fringe submission_channel requires_no_work_reports starts_on subcontract_completed_on
      prime_contract_completed_on next_payroll_sequence_number
    ].freeze
    REGIME_ATTRIBUTES = %i[regime_key effective_on ends_on paid_holidays_per_year_required].freeze
    CLASSIFICATION_ATTRIBUTES = %i[code name timekeeping_work_category_id guam_ccpwr_occupation_key].freeze
    AUDIT_IGNORED = %w[updated_at].freeze

    module_function

    # Yields the locked company and the open switch row; raises
    # ModuleSwitch::Off or PlatformEntitlements::ModuleNotEntitled otherwise.
    # revalidate runs after the locks, before anything is read or written.
    def with_open_switch!(company, revalidate: nil)
      Current.prevent_view_as_side_effects!
      ModuleSwitch.with_open_locks(company, [ KEY ], company_lock: "FOR NO KEY UPDATE") do |locked|
        revalidate&.call
        switch = locked.fetch(:activations)[KEY]
        raise ModuleSwitch::Off, OFF_MESSAGE unless switch

        PlatformEntitlements.require_switch!(locked.fetch(:company), KEY)
        yield locked.fetch(:company), switch
      end
    end

    def create_project!(company:, actor:, attrs:, revalidate: nil)
      attrs = normalize(attrs)
      with_open_switch!(company, revalidate: revalidate) do |locked, switch|
        project = CertifiedPayrollProject.new(slice(attrs, PROJECT_ATTRIBUTES))
        project.company = locked
        project.created_by = actor
        persist!(project)
        audit!(locked, actor, switch, "certified_payroll_project#create", project, created: true)
        project
      end
    end

    def update_project!(project:, actor:, attrs:, revalidate: nil)
      attrs = normalize(attrs)
      with_open_switch!(project.company, revalidate: revalidate) do |locked, switch|
        project = CertifiedPayrollProject.where(company_id: locked.id).lock.find(project.id)
        changes = slice(attrs, PROJECT_ATTRIBUTES)
        status = attrs[:status].presence
        raise Invalid, "Restore this project before editing it." if project.archived? && changes.any? && (status.nil? || status == "archived")

        project.assign_attributes(changes)
        apply_status(project, status, actor) if status
        check_sequence_number!(project)
        late_weeks = Reports.weeks_made_late(project)
        persist!(project)
        extra = late_weeks.any? ? { late_report_weeks: late_weeks.map(&:iso8601) } : {}
        audit!(locked, actor, switch, "certified_payroll_project#update", project, **extra)
        project
      end
    end

    def add_regime!(project:, actor:, attrs:, revalidate: nil)
      attrs = normalize(attrs)
      with_open_switch!(project.company, revalidate: revalidate) do |locked, switch|
        project = CertifiedPayrollProject.where(company_id: locked.id).lock.find(project.id)
        raise Invalid, "Restore this project before changing its regimes." if project.archived?

        regime = CertifiedPayrollProjectRegime.new(slice(attrs, REGIME_ATTRIBUTES).except(:paid_holidays_per_year_required))
        regime.company = locked
        regime.project = project
        regime.created_by = actor
        regime.paid_holidays_per_year_required = if attrs[:paid_holidays_per_year_required].present?
          attrs[:paid_holidays_per_year_required]
        elsif CertifiedPayrollRuleSet::REGIME_KEYS.include?(regime.regime_key) && regime.effective_on
          default_holidays(regime)
        else
          0
        end
        persist!(regime)
        audit!(locked, actor, switch, "certified_payroll_project_regime#create", regime, created: true, project_id: project.id)
        regime
      end
    end

    def update_regime!(regime:, actor:, attrs:, revalidate: nil)
      attrs = normalize(attrs)
      with_open_switch!(regime.company, revalidate: revalidate) do |locked, switch|
        project = CertifiedPayrollProject.where(company_id: locked.id).lock.find(regime.project_id)
        raise Invalid, "Restore this project before changing its regimes." if project.archived?

        regime = CertifiedPayrollProjectRegime.where(company_id: locked.id, project_id: project.id).lock.find(regime.id)
        if attrs[:regime_key].present? && attrs[:regime_key] != regime.regime_key
          raise Invalid, "A layer keeps its regime. End this layer and add a new one instead."
        end

        regime.assign_attributes(slice(attrs, REGIME_ATTRIBUTES).except(:regime_key))
        persist!(regime)
        audit!(locked, actor, switch, "certified_payroll_project_regime#update", regime, project_id: project.id)
        regime
      end
    end

    # A layer entered by mistake can be removed until a later record refers to
    # it (the foreign keys of those tables refuse); after that, end it.
    def remove_regime!(regime:, actor:, revalidate: nil)
      with_open_switch!(regime.company, revalidate: revalidate) do |locked, switch|
        project = CertifiedPayrollProject.where(company_id: locked.id).lock.find(regime.project_id)
        raise Invalid, "Restore this project before changing its regimes." if project.archived?

        regime = CertifiedPayrollProjectRegime.where(company_id: locked.id, project_id: project.id).lock.find(regime.id)
        before = regime.attributes.except(*AUDIT_IGNORED)
        begin
          regime.transaction(requires_new: true) { regime.destroy! }
        rescue ActiveRecord::InvalidForeignKey
          raise Conflict, "Something already refers to this layer, so it can't be removed. Set an end date instead."
        rescue ActiveRecord::CheckViolation
          # docs/certified-payroll/CALCULATION_DESIGN.md §3.3: a frozen line names this layer.
          raise Conflict, "This layer was used on an approved payroll, so it can't be removed. Set an end date instead."
        end
        audit_record!(locked, actor, switch, "certified_payroll_project_regime#destroy", regime,
          { changed_fields: before.keys.sort, before_values: before, project_id: project.id })
        regime
      end
    end

    def create_classification!(company:, actor:, attrs:, revalidate: nil)
      attrs = normalize(attrs)
      with_open_switch!(company, revalidate: revalidate) do |locked, switch|
        classification = CertifiedPayrollClassification.new(slice(attrs, CLASSIFICATION_ATTRIBUTES))
        classification.company = locked
        classification.created_by = actor
        persist!(classification)
        audit!(locked, actor, switch, "certified_payroll_classification#create", classification, created: true)
        classification
      end
    end

    def update_classification!(classification:, actor:, attrs:, revalidate: nil)
      attrs = normalize(attrs)
      with_open_switch!(classification.company, revalidate: revalidate) do |locked, switch|
        classification = CertifiedPayrollClassification.where(company_id: locked.id).lock.find(classification.id)
        changes = slice(attrs, CLASSIFICATION_ATTRIBUTES)
        status = attrs[:status].presence
        raise Invalid, "Restore this classification before editing it." if classification.archived? && changes.any? && (status.nil? || status == "archived")

        classification.assign_attributes(changes)
        apply_status(classification, status, actor) if status
        persist!(classification)
        audit!(locked, actor, switch, "certified_payroll_classification#update", classification)
        classification
      end
    end

    # Report numbers only go forward (CP-1.5): the next number can't fall to
    # or below one a report already uses.
    def check_sequence_number!(project)
      return unless project.will_save_change_to_next_payroll_sequence_number?

      used = CertifiedPayrollReport.where(company_id: project.company_id, project_id: project.id).maximum(:payroll_sequence_number)
      return if used.nil? || project.next_payroll_sequence_number.to_i > used

      raise Invalid, "Report ##{used} already exists, so the next report number must be #{used + 1} or more."
    end

    def normalize(attrs)
      source = attrs.respond_to?(:to_unsafe_h) ? attrs.to_unsafe_h : attrs.to_h
      source.symbolize_keys
    end

    def slice(attrs, allowed)
      normalize(attrs).slice(*allowed)
    end

    def default_holidays(regime)
      CertifiedPayrollProjectRegime.default_paid_holidays(regime.regime_key, on: regime.effective_on)
    rescue CertifiedPayroll::Rules::NotFound => error
      raise Invalid, "The rule library has no #{regime.regime_key} version to take the paid-holiday requirement from (#{error.message})."
    end

    def apply_status(record, status, actor)
      allowed = record.class::STATUSES
      raise Invalid, "Status must be one of: #{allowed.join(', ')}." unless allowed.include?(status)

      if status == "archived"
        record.archived_at ||= Time.current
        record.archived_by ||= actor
      else
        record.archived_at = nil
        record.archived_by = nil
      end
      record.status = status
    end

    def persist!(record, overlap_message: "That layer overlaps another layer of the same regime on this project.")
      record.save!
    rescue ActiveRecord::RecordInvalid => error
      raise Invalid.new(error.record.errors.full_messages.to_sentence, details: error.record.errors.to_hash)
    rescue ActiveRecord::RecordNotUnique
      raise Conflict, "Another record already uses that code, name or link. Reload and try again."
    rescue ActiveRecord::CheckViolation => error
      # The database guards (CertifiedPayrollGuards) word their refusals for people.
      message = error.cause.try(:result)&.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY).presence
      # The frozen-line guards (CertifiedPayrollLineGuards) prefix a code for logs; people see the sentence.
      raise Conflict, message ? message.sub(/\Acertified_[a-z_]+: /, "").upcase_first : "That change isn't allowed."
    rescue ActiveRecord::StatementInvalid => error
      raise unless error.cause.is_a?(PG::ExclusionViolation)

      raise Conflict, overlap_message
    end

    # A create records every value; an update records the changed fields with
    # their values before and after.
    def audit!(company, actor, switch, action, record, created: false, subject: nil, **extra)
      if created
        values = record.attributes.except(*AUDIT_IGNORED)
        metadata = { changed_fields: values.keys.sort, after_values: values }
      else
        changes = record.saved_changes.except(*AUDIT_IGNORED)
        metadata = { changed_fields: changes.keys.sort, before_values: changes.transform_values(&:first),
                     after_values: changes.transform_values(&:last) }
      end
      audit_record!(company, actor, switch, action, record, metadata.merge(extra), subject: subject)
    end

    def audit_record!(company, actor, switch, action, record, metadata, subject: nil)
      AuditLog.record!(
        user: actor,
        company_id: company.id,
        organization_id: company.organization_id,
        action: action,
        record_type: record.class.name,
        record_id: record.id,
        subject_name: subject || record.try(:name) || record.try(:regime_key),
        event_category: "activity",
        metadata: metadata.merge(module_switch_id: switch.id)
      )
    end
  end
end
