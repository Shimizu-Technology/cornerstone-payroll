# frozen_string_literal: true

module QuickbooksHistory
  class LifecycleService
    ACKNOWLEDGEMENT = "I understand this imports authoritative source snapshots and does not recalculate payroll."

    def initialize(batch:, actor:)
      @batch = batch
      @actor = actor
    end

    def apply!(acknowledgement:)
      ensure_authorized_actor!
      batch.reload
      return batch if batch.applied? || batch.locked?
      raise ArgumentError, "Only a previewed historical import can be applied" unless batch.previewed?
      verify_source_files!(action: "applying")

      HistoricalImportBatch.transaction do
        Company.lock.find(batch.company_id)
        batch.lock!
        ensure_authorized_actor!(lock: true)
        return batch if batch.applied? || batch.locked?
        raise ArgumentError, "Only a previewed historical import can be applied" unless batch.previewed?
        raise ArgumentError, "Resolve every reconciliation error before applying" if batch.blocking_errors?
        raise ArgumentError, "Review every QuickBooks worker before applying" if batch.unresolved_worker_count.positive?
        raise ArgumentError, "Confirm the authoritative snapshot acknowledgement" unless acknowledgement.to_s == ACKNOWLEDGEMENT
        raise ArgumentError, "Every original QuickBooks source file must be retained and verified before applying" unless batch.source_files_complete_and_verified?

        verify_preview_totals!
        ensure_no_applied_duplicates!
        batch.update!(
          status: "applied",
          applied_by: actor,
          applied_at: Time.current,
          apply_acknowledgement: acknowledgement
        )
      end
      batch
    end

    def lock!
      ensure_authorized_actor!
      batch.reload
      return batch if batch.locked?
      raise ArgumentError, "Apply the historical import before locking it" unless batch.applied?
      verify_source_files!(action: "locking")

      batch.with_lock do
        ensure_authorized_actor!(lock: true)
        return batch if batch.locked?
        raise ArgumentError, "Apply the historical import before locking it" unless batch.applied?
        raise ArgumentError, "Reconciliation must pass before the historical import can be locked" unless batch.reconciliation_summary.to_h["passed"] == true
        raise ArgumentError, "Every non-summary paycheck must reconcile before locking" if batch.historical_paychecks.where(reconciliation_status: "unmatched").exists?
        raise ArgumentError, "Review every QuickBooks worker before locking" if batch.unresolved_worker_count.positive?
        raise ArgumentError, "Every original QuickBooks source file must be retained and verified before locking" unless batch.source_files_complete_and_verified?
        unless batch.historical_import_cutover_review&.approved?
          raise ArgumentError, "Approve the verified QuickBooks cutover review before locking"
        end

        verify_preview_totals!
        batch.update!(status: "locked", locked_by: actor, locked_at: Time.current)
      end
      batch
    end

    private

    attr_reader :batch, :actor

    def ensure_authorized_actor!(lock: false)
      if lock
        @actor = User.lock.find_by(id: actor&.id)
        batch.company.company_assignments.where(user_id: actor&.id).lock.load
      end
      authorized = actor.present? &&
        actor.can_access_company?(batch.company_id) &&
        StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: batch.company)
      return if authorized

      raise ArgumentError, "An attributed manager or administrator with company access is required"
    end

    def verify_preview_totals!
      expected = batch.preview_summary.to_h
      raise ArgumentError, "Preview paycheck count no longer matches staged history" unless expected.fetch("paycheck_count").to_i == batch.historical_paychecks.count
      raise ArgumentError, "Preview period count no longer matches staged history" unless expected.fetch("period_count").to_i == batch.historical_pay_periods.count
      raise ArgumentError, "Preview worker count no longer matches staged history" unless expected.fetch("worker_count").to_i == batch.historical_workers.count

      expected_totals = expected.fetch("totals", {})
      ImportService::MONEY_FIELDS.each do |field|
        actual = batch.historical_paychecks.sum(field).to_d.round(2)
        expected_value = BigDecimal(expected_totals.fetch(field.to_s, "0")).round(2)
        raise ArgumentError, "Preview #{field.to_s.humanize.downcase} no longer matches staged history" unless actual == expected_value
      end
    end

    def verify_source_files!(action:)
      result = SourceFileVerificationService.new(batch: batch, actor: actor).call
      return if result.all_verified

      raise ArgumentError, "Every original QuickBooks source file must be retained and verified before #{action}"
    rescue ClientDocumentScanner::Blocked => e
      raise ArgumentError, e.message
    rescue R2StorageService::ConfigurationError, R2StorageService::DownloadError
      raise ArgumentError, "QuickBooks source files could not be verified before #{action}"
    end

    def ensure_no_applied_duplicates!
      keys = batch.historical_paychecks.pluck(:external_key)
      duplicate = keys.each_slice(ImportService::EXTERNAL_KEY_QUERY_BATCH_SIZE).any? do |key_slice|
        HistoricalPaycheck.joins(:historical_import_batch)
                           .where(company_id: batch.company_id, external_key: key_slice)
                           .where.not(historical_import_batch_id: batch.id)
                           .merge(HistoricalImportBatch.visible_history)
                           .exists?
      end
      raise ArgumentError, "One or more paycheck snapshots already exist in applied QuickBooks history" if duplicate
    end
  end
end
