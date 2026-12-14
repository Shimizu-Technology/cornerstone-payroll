# frozen_string_literal: true

module CertifiedPayroll
  # Every write to wage determinations and their trade rates (docs/certified-
  # payroll/BUILD_PLAN.md CP-0.4). It uses the same lock chain as Setup:
  # Organization -> Company -> the open payroll.certified_payroll switch, then
  # re-checks that the switch is open and the company entitled, so every
  # certified payroll write for a company is serialised. A revision is added
  # without touching earlier ones, except that an earlier revision with no end
  # date is closed the day before the new one takes effect (an open-ended
  # revision would otherwise overlap it). Each change writes its audit log row in
  # the same transaction.
  module WageDeterminationSetup
    WD_ATTRIBUTES = %i[wd_number modification_number construction_type effective_on ends_on change_reason source_url].freeze
    RATE_ATTRIBUTES = %i[basic_hourly_rate fringe_hourly_rate is_conformance conformance_sf1444_status conformance_retroactive_from].freeze
    # docs/certified-payroll/CALCULATION_DESIGN.md §3.3: a frozen certified line used this rate.
    FROZEN_RATE = "This rate was used on an approved payroll and can't be changed. Add a new WD revision instead."
    OVERLAP = "That revision overlaps another revision of this regime layer."
    ARCHIVED = "Restore this project before changing its wage determinations."

    # An import with errors: nothing was written, and the rows say why.
    class ImportRejected < StandardError
      attr_reader :import

      def initialize(import)
        super("Some rows could not be imported.")
        @import = import
      end
    end

    module_function

    def create!(project:, actor:, attrs:, revalidate: nil)
      attrs = Setup.normalize(attrs)
      Setup.with_open_switch!(project.company, revalidate: revalidate) do |locked, switch|
        project = lock_project!(locked, project.id)
        layer = CertifiedPayrollProjectRegime.where(company_id: locked.id, project_id: project.id).lock
          .find_by(id: scalar_id(attrs[:project_regime_id], "The regime layer"))
        raise Setup::Invalid, "Choose one of this project's regime layers." unless layer

        wd = CertifiedPayrollWageDetermination.new(Setup.slice(attrs, WD_ATTRIBUTES))
        wd.company = locked
        wd.project = project
        wd.project_regime = layer
        wd.created_by = actor
        wd.wd_source_type = CertifiedPayrollWageDetermination::SOURCE_BY_REGIME[layer.regime_key]
        wd.change_reason = "initial_award" if attrs[:change_reason].blank?
        closed = fit_between_neighbours(wd)
        close_revision!(locked, actor, switch, closed, wd) if closed
        persist!(wd)
        Setup.audit!(locked, actor, switch, "certified_payroll_wage_determination#create", wd, created: true,
          subject: wd.label, project_id: project.id, closed_revision_id: closed&.id)
        wd
      end
    end

    def update!(wage_determination:, actor:, attrs:, revalidate: nil)
      attrs = Setup.normalize(attrs)
      Setup.with_open_switch!(wage_determination.company, revalidate: revalidate) do |locked, switch|
        wd = lock_wd!(locked, wage_determination.id)
        layer_id = scalar_id(attrs[:project_regime_id], "The regime layer")
        if layer_id && layer_id != wd.project_regime_id
          raise Setup::Invalid, "A revision stays on its regime layer. Add a new revision on the other layer instead."
        end

        wd.assign_attributes(Setup.slice(attrs, WD_ATTRIBUTES))
        persist!(wd)
        Setup.audit!(locked, actor, switch, "certified_payroll_wage_determination#update", wd, subject: wd.label, project_id: wd.project_id)
        wd
      end
    end

    # Stores the incorporated PDF privately, then records it on the revision. The
    # object is written before the transaction, so a failed write removes it. A
    # replaced document stays in storage (it is a retained record); the audit row
    # names the one it replaced.
    def attach_document!(wage_determination:, actor:, file:, revalidate: nil, storage: R2StorageService.new, ip_address: nil, user_agent: nil)
      attempted_key = nil
      Current.prevent_view_as_side_effects!
      company = wage_determination.company
      # Checked before anything is stored; the locked check inside still decides.
      PlatformEntitlements.require_switch!(company, Setup::KEY)
      raise ModuleSwitch::Off, Setup::OFF_MESSAGE unless ModuleSwitch.on?(company, Setup::KEY)
      raise Setup::Invalid, ARCHIVED if wage_determination.project.archived?

      validated = begin
        WdDocumentValidator.new(file).validate!
      rescue WdDocumentValidator::InvalidFile => error
        raise Setup::Invalid.new("The file #{error.message}", details: { file: [ error.message ] })
      end
      key = StagingStoragePolicy.new_key(
        "certified_payroll/company_#{company.id}/wage_determinations/#{Time.current.utc.strftime('%Y/%m')}/#{SecureRandom.uuid}.pdf"
      )
      # The key is fresh to this request, so anything found under it afterwards was written by it. Noted
      # before the upload: a timeout can drop the response after the object is stored.
      attempted_key = key
      # Written before the transaction so the company lock isn't held across the upload.
      storage.upload_immutable_private(key, validated.bytes, content_type: validated.content_type)
      Setup.with_open_switch!(company, revalidate: revalidate) do |locked, switch|
        wd = lock_wd!(locked, wage_determination.id)
        previous = wd.document? ? { storage_key: wd.source_document_storage_key, sha256: wd.source_document_sha256, filename: wd.source_document_filename } : nil
        wd.assign_attributes(
          source_document_storage_key: key, source_document_filename: validated.original_filename,
          source_document_content_type: validated.content_type, source_document_byte_size: validated.byte_size,
          source_document_sha256: validated.sha256, source_document_uploaded_at: Time.current, source_document_uploaded_by: actor
        )
        persist!(wd)
        Setup.audit_record!(locked, actor, switch, "certified_payroll_wage_determination#attach_document", wd, {
          changed_fields: %w[source_document], project_id: wd.project_id, filename: validated.original_filename,
          byte_size: validated.byte_size, sha256: validated.sha256, storage_key: key, replaced: previous,
          ip_address: ip_address, user_agent: user_agent
        }.compact, subject: wd.label)
        wd
      end
    rescue StandardError => error
      # Never remove an object this request didn't write: a key that already existed was someone else's.
      unless attempted_key.nil? || error.is_a?(R2StorageService::ObjectAlreadyExistsError)
        reconcile_failed_upload!(storage, wage_determination.company_id, attempted_key)
      end
      raise
    end

    def create_rate!(wage_determination:, actor:, attrs:, revalidate: nil)
      attrs = Setup.normalize(attrs)
      Setup.with_open_switch!(wage_determination.company, revalidate: revalidate) do |locked, switch|
        wd = lock_wd!(locked, wage_determination.id)
        classification = CertifiedPayrollClassification.where(company_id: locked.id).find_by(id: scalar_id(attrs[:classification_id], "The classification"))
        raise Setup::Invalid, "Choose one of this company's classifications." unless classification

        rate = CertifiedPayrollWdRate.new(Setup.slice(attrs, RATE_ATTRIBUTES))
        rate.company = locked
        rate.wage_determination = wd
        rate.classification = classification
        rate.created_by = actor
        persist!(rate)
        Setup.audit!(locked, actor, switch, "certified_payroll_wd_rate#create", rate, created: true,
          subject: "#{wd.label} / #{classification.name}", project_id: wd.project_id, wage_determination_id: wd.id)
        rate
      end
    end

    def update_rate!(rate:, actor:, attrs:, revalidate: nil)
      attrs = Setup.normalize(attrs)
      Setup.with_open_switch!(rate.company, revalidate: revalidate) do |locked, switch|
        wd = lock_wd!(locked, rate.wage_determination_id)
        rate = CertifiedPayrollWdRate.where(company_id: locked.id, wage_determination_id: wd.id).lock.find(rate.id)
        classification_id = scalar_id(attrs[:classification_id], "The classification")
        if classification_id && classification_id != rate.classification_id
          raise Setup::Invalid, "A rate stays on its classification. Remove it and add a rate for the other classification instead."
        end

        rate.assign_attributes(Setup.slice(attrs, RATE_ATTRIBUTES))
        persist!(rate)
        Setup.audit!(locked, actor, switch, "certified_payroll_wd_rate#update", rate,
          subject: "#{wd.label} / #{rate.classification.name}", project_id: wd.project_id, wage_determination_id: wd.id)
        rate
      end
    end

    def destroy_rate!(rate:, actor:, revalidate: nil)
      Setup.with_open_switch!(rate.company, revalidate: revalidate) do |locked, switch|
        wd = lock_wd!(locked, rate.wage_determination_id)
        rate = CertifiedPayrollWdRate.where(company_id: locked.id, wage_determination_id: wd.id).lock.find(rate.id)
        before = rate.attributes.except(*Setup::AUDIT_IGNORED)
        begin
          rate.transaction(requires_new: true) { rate.destroy! }
        rescue ActiveRecord::CheckViolation
          raise Setup::Conflict, FROZEN_RATE
        end
        Setup.audit_record!(locked, actor, switch, "certified_payroll_wd_rate#destroy", rate,
          { changed_fields: before.keys.sort, before_values: before, project_id: wd.project_id, wage_determination_id: wd.id },
          subject: "#{wd.label} / #{rate.classification.name}")
        rate
      end
    end

    # Reads and checks the pasted rates without writing anything.
    def preview_rates(wage_determination:, text:)
      WdRateImport.new(wage_determination: wage_determination, text: text)
    rescue WdRateImport::Invalid => error
      raise Setup::Invalid, error.message
    end

    # Applies the pasted rates all or none. Raises ImportRejected, with the rows,
    # when any row has an error, so nothing is written.
    def import_rates!(wage_determination:, actor:, text:, revalidate: nil)
      Setup.with_open_switch!(wage_determination.company, revalidate: revalidate) do |locked, switch|
        wd = lock_wd!(locked, wage_determination.id)
        import = preview_rates(wage_determination: wd, text: text)
        raise ImportRejected, import unless import.valid?

        result = begin
          wd.transaction(requires_new: true) { import.apply!(actor: actor) }
        rescue ActiveRecord::RecordInvalid => error
          raise Setup::Invalid.new(error.record.errors.full_messages.to_sentence, details: error.record.errors.to_hash)
        rescue ActiveRecord::CheckViolation
          raise Setup::Conflict, FROZEN_RATE
        end
        Setup.audit_record!(locked, actor, switch, "certified_payroll_wd_rate#import", wd,
          { changed_fields: %w[rates], project_id: wd.project_id, wage_determination_id: wd.id }.merge(result), subject: wd.label)
        import
      end
    end

    def persist!(record)
      Setup.persist!(record, overlap_message: OVERLAP)
    end

    # An id as sent: an integer or a string of digits. An array, hash or text that
    # isn't a number is refused, not coerced; nil when nothing was sent.
    def scalar_id(value, name)
      return nil if value.nil? || (value.is_a?(String) && value.strip.empty?)
      return value if value.is_a?(Integer) && value.positive?
      return value.strip.to_i if value.is_a?(String) && value.strip.match?(/\A\d+\z/)

      raise Setup::Invalid, "#{name} must be a number."
    end

    def lock_project!(company, project_id)
      project = CertifiedPayrollProject.where(company_id: company.id).lock.find(project_id)
      raise Setup::Invalid, ARCHIVED if project.archived?

      project
    end

    # Locks the project, then the determination, in the same order create! uses
    # (project, layer, determination), so no two writers can wait on each other.
    # A determination never changes project, so reading it first is safe.
    def lock_wd!(company, id)
      project_id = CertifiedPayrollWageDetermination.where(company_id: company.id, id: id).pick(:project_id)
      raise ActiveRecord::RecordNotFound unless project_id

      lock_project!(company, project_id)
      CertifiedPayrollWageDetermination.where(company_id: company.id).lock.find(id)
    end

    # Places a new revision between its neighbours on the layer. With no end
    # date it runs to the day before the next revision, and an earlier revision
    # that was open-ended is closed the day before this one. Returns the closed one.
    def fit_between_neighbours(wd)
      return unless wd.effective_on
      # A revision outside its layer is refused by its own validation; don't touch the earlier one first.
      layer = wd.project_regime
      return if wd.effective_on < layer.effective_on || (layer.ends_on && wd.effective_on > layer.ends_on)

      siblings = CertifiedPayrollWageDetermination.where(project_regime_id: wd.project_regime_id).lock
      # Only a revision given no end date runs to the next one; an end date that was typed but can't be read stays unread, for validation.
      if wd.ends_on.nil? && wd.read_attribute_before_type_cast("ends_on").to_s.strip.empty?
        following = siblings.where("effective_on > ?", wd.effective_on).order(:effective_on).first
        wd.ends_on = following.effective_on - 1 if following
      end
      previous = siblings.where("effective_on < ?", wd.effective_on).order(:effective_on).last
      return unless previous && previous.ends_on.nil?

      previous.ends_on = wd.effective_on - 1
      previous
    end

    # Saved before the new revision, which would otherwise overlap it.
    def close_revision!(company, actor, switch, closed, wd)
      persist!(closed)
      Setup.audit!(company, actor, switch, "certified_payroll_wage_determination#close", closed,
        subject: closed.label, project_id: closed.project_id, closed_by_revision: wd.label)
    end

    # The object was written before the row. Remove it unless a row names it;
    # if storage can't be reached, queue the key for the cleanup job.
    def reconcile_failed_upload!(storage, company_id, key)
      return if CertifiedPayrollWageDetermination.document_key_used?(key)

      storage.delete(key)
    rescue StandardError => error
      begin
        PortalUploadCleanup.find_or_create_by!(company_id: company_id, file_key: key)
      rescue StandardError => persistence_error
        Rails.logger.error("Wage determination upload cleanup intent unavailable: #{persistence_error.class.name}")
      end
      Rails.logger.error("Wage determination upload cleanup scheduled: #{error.class.name}")
    end
  end
end
