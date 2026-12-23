# frozen_string_literal: true

module TimeTracking
  class ExactLineCorrectionService
    PURPOSE = "time_tracking_exact_accounting_correction"

    def initialize(import:, source_user_id:, source_time_entry_id:, line_key:, actor:)
      @import = import
      @source = import.time_tracking_source
      @actor = actor
      @identity = [ source_user_id.to_s, source_time_entry_id.to_s, line_key.to_s ]
    end

    def preview
      require_legacy_owned_period!
      context = validated_context!(remote_proof: fetch_remote_proof)
      money = financial_preview(context)
      proof = proof_digest(context, money)
      {
        preview_token: verifier.generate({ "import_id" => @import.id, "actor_id" => @actor.id,
          "identity" => @identity, "proof_digest" => proof }, purpose: PURPOSE, expires_in: 15.minutes),
        proof_digest: proof, source_user_id: @identity[0], source_time_entry_id: @identity[1], line_key: @identity[2],
        original_source_time_entry_version: frozen_line(context[:allocation].time_tracking_import, context[:allocation])["source_time_entry_version"],
        source_change: context[:line], **context[:line].slice("total_hours", "regular_hours", "overtime_hours").symbolize_keys, original_pay_period_id: context[:original].pay_period_id,
        original_payroll_item_id: context[:original].id, original_check_number: context[:original].check_number,
        frozen_origin_pay_period_id: context[:origin].pay_period_id, frozen_origin_payroll_item_id: context[:origin].id,
        financial_successor_link_ids: context[:target_proof]["financial_links"].map { |link| link["id"] },
        employee_name: context[:original].employee.full_name, pay_date: @import.pay_period.pay_date,
        original: money[:original], corrected: money[:corrected], deltas: money[:deltas],
        accounting_only: true
      }
    end

    def confirm!(preview_token:, reason:, acknowledge_accounting_only:)
      require_legacy_owned_period!
      token = verifier.verified(preview_token.to_s, purpose: PURPOSE)
      unless token && token["import_id"] == @import.id && token["actor_id"] == @actor.id && token["identity"] == @identity
        raise ArgumentError, "Correction preview expired or belongs to another operator; review it again"
      end
      reason = reason.to_s.strip
      unless ActiveModel::Type::Boolean.new.cast(acknowledge_accounting_only) && reason.length >= 10
        raise ArgumentError, "Acknowledge no new payment or recovery and enter a reason of at least 10 characters"
      end
      validate_actor!
      # Committed replay remains available while the remote source is offline.
      remote_proof = fetch_remote_proof unless existing_disposition
      disposition = nil
      created_receipt = nil
      ModuleSwitch.with_open_locks(
        @source.company,
        ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS,
        organization_lock: "FOR SHARE"
      ) do
        @import.pay_period.lock!
        @source.lock!
        @actor.lock!
        validate_actor!
        # Re-checked here, after the User lock, so the fence row is taken
        # FOR SHARE in this write's transaction in the User -> Fence order the
        # handshake transitions use.
        require_legacy_owned_period!
        @import.lock!
        # The exact line is a stable idempotency key. A crash after commit can
        # replay the same signed preview without creating another supplemental.
        disposition = existing_disposition
        if disposition
          disposition.verified!
          raise ArgumentError, "Correction preview does not match the committed disposition" unless disposition.proof_digest == token["proof_digest"]
          next
        end
        context = validated_context!(remote_proof: remote_proof)
        context[:target_resolver].lock!
        context = validated_context!(remote_proof: remote_proof)
        money = financial_preview(context)
        proof = proof_digest(context, money)
        raise ArgumentError, "Source or payroll history changed; review the accounting correction again" unless proof == token["proof_digest"]
        # After the target lock (the original paycheck's row comes first), so
        # the cutover guard's advisory locks are the last ones taken.
        disposition = with_cutover_guard(context, proof) do
          issuer = IssueCorrectivePaycheckService.new(
            original_pay_period: context[:original].pay_period, employee: context[:original].employee,
            corrected_inputs: context[:inputs], pay_date: @import.pay_period.pay_date,
            reason: reason, actor: @actor, source_accounting_target: context[:target_resolver],
            defer_receipt_notification: true)
          period, item = issuer.issue!
          created_receipt = issuer.created_receipt
          created = TimeTrackingCorrectionDisposition.create!(
            company_id: @source.company_id, time_tracking_source: @source, time_tracking_import: @import,
            original_allocation: context[:allocation], corrective_payroll_item: item, created_by: @actor,
            source_instance_id: @source.expected_source_instance_id, batch_id: @import.external_batch_id,
            batch_checksum: @import.external_batch_checksum, source_user_id: @identity[0],
            source_user_uuid: context[:employee]["source_user_uuid"], source_time_entry_id: @identity[1],
            line_key: @identity[2], source_kind: "correction", line_snapshot: context[:line], proof_digest: proof,
            reason: reason, **context[:line].slice("total_hours", "regular_hours", "overtime_hours").symbolize_keys)
          event_id = "cornerstone:accounting-correction:#{SecureRandom.uuid}"
          TimeTrackingCorrectionReceipt.create!(time_tracking_correction_disposition: created,
            event_id: event_id, payload: receipt_payload(created, period, item, event_id))
          created
        end
      end
      PortalNotifications.enqueue_commit_receipt_after_commit!(created_receipt, actor: @actor) if created_receipt
      ActiveRecord.after_all_transactions_commit { disposition.time_tracking_correction_receipt.dispatch! }
      disposition
    rescue IssueCorrectivePaycheckService::CorrectionError => e
      raise ArgumentError, e.message
    end

    private

    def existing_disposition
      TimeTrackingCorrectionDisposition.find_by(time_tracking_source: @source,
        source_instance_id: @source.expected_source_instance_id, batch_id: @import.external_batch_id,
        source_user_id: @identity[0], source_time_entry_id: @identity[1], line_key: @identity[2])
    end

    # Under a native_active period ownership fence the corrective paycheck is
    # late legacy work on the original paycheck's prior period (p4.02, #893):
    # one live correction per original paycheck, bound to this exact line and
    # its reviewed proof. Without that fence the block runs as before.
    # Organization and Company are already held from ModuleSwitch.with_open_locks.
    def with_cutover_guard(context, proof, &)
      Timekeeping::Cutover::LiveLegacyWork.with_company_lock(@source.company) { cutover_guard(context, proof, &) }
    end

    def cutover_guard(context, proof, &)
      original = context[:original]
      Timekeeping::Cutover::LiveLegacyWork.call(company: @source.company, period: original.pay_period,
        action_type: "correction", obligation_key: "payroll_item:#{original.id}",
        key_parts: [ "exact_line", @source.id, @source.expected_source_instance_id, @import.external_batch_id, *@identity ],
        evidence_sha256: proof,
        outcome: lambda { |row|
          { "status" => "applied", "correction_id" => row.id, "payroll_item_id" => row.corrective_payroll_item_id,
            "payload_sha256" => proof }
        },
        replay: ->(_outcome) { existing_disposition || raise(ArgumentError, "The recorded correction is missing; review it with payroll support") },
        &)
    end

    def validate_actor!
      @actor.reload
      unless @actor.active? && @actor.can_access_company?(@source.company_id) && StaffRolePolicy.allowed?(@actor, :payroll_operations)
        raise ArgumentError, "Operator no longer has payroll access to this company"
      end
    end

    def remote_binding
      CanonicalPayload.checksum({ source: @source.attributes.except("updated_at"),
        import: @import.attributes.slice("id", "pay_period_id", "time_tracking_source_id", "external_batch_id",
          "external_batch_checksum", "source_payload_hash", "raw_payload") }.deep_stringify_keys)
    end

    def fetch_remote_proof
      @source.reload
      @import.reload
      # p5.04: a retired AIRE source is never asked while the detached gate is on.
      gate = Timekeeping::Retirement::DetachedCheckCorrectionGate
      if !@source.active? && gate.flag_on? && gate.enabled_for?(@source.company)
        raise ArgumentError, "Source ownership or availability changed"
      end
      validate_actor!
      validate_batch!(@import)
      binding = remote_binding
      payload = Client.new(@source).payroll_batch(batch_id: @import.external_batch_id)
      verify_remote_payload!(payload)
      { binding: binding }
    end

    def verify_remote_payload!(remote)
      PayrollBatchPayloadValidator.new(payload: remote, start_date: @import.start_date,
        end_date: @import.end_date, expected_source: @source.connector.source_identifier).validate!
      remote_identity = ConnectionIdentity.validate!(source: @source, payload: remote)
      unless remote_identity.source_instance_id == @source.expected_source_instance_id &&
        remote.dig("export", "checksum") == @import.external_batch_checksum &&
        CanonicalPayload.checksum(remote.except("export")) == CanonicalPayload.checksum(@import.raw_payload.except("export"))
        raise ArgumentError, "The frozen source batch changed; investigate before resolving this correction"
      end
    rescue PayrollBatchPayloadValidator::Error, ConnectionIdentity::Error => e
      raise ArgumentError, e.message
    end

    # A native-owned period is never corrected from the external source
    # (p3.16, #889); legacy periods keep this named action.
    def require_legacy_owned_period!
      Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: @import.pay_period)
    end

    def validated_context!(remote_proof:)
      validate_actor!
      raise ArgumentError, "Only an editable previewed finalized import can resolve a correction" unless @import.finalized_batch? && @import.status == "previewed" && @import.pay_period.can_edit?
      # In confirm! this runs under the pay period and source locks a lock reopen takes too.
      if AirePayrollCalendarPeriod.superseded_batch?(source: @source, batch_id: @import.external_batch_id)
        raise ArgumentError, "This time tracking batch was replaced when its lock was reopened. Wait for the new lock."
      end
      raise ArgumentError, "Source ownership or availability changed" unless @source.active? && @source.company_id == @import.pay_period.company_id && @actor&.active?
      @source.connector.require!(:finalized_batch_v2)
      @source.connector.require!(:exact_line_receipts_v2)
      raise ArgumentError, "Verify this source installation and approve historical reconciliation first" unless @source.remote_identity_pinned? && @source.historical_reconciliation_complete?
      validate_batch!(@import)
      unless remote_proof && remote_proof[:binding] == remote_binding
        raise ArgumentError, "Source connection or frozen import changed; review the accounting correction again"
      end
      employee = Array(@import.raw_payload["employees"]).find { |row| row["source_user_id"].to_s == @identity[0] }
      line = Array(employee&.dig("adjustments")).find { |row| row["source_time_entry_id"].to_s == @identity[1] && row["line_key"].to_s == @identity[2] }
      unless line && employee["source_user_uuid"].present? &&
        line["source_kind"] == "correction" && line["total_hours"].to_d.negative? &&
        line["regular_hours"].to_d <= 0 && line["overtime_hours"].to_d <= 0
        raise ArgumentError, "Review requires the exact negative correction line for this employee"
      end
      allocations = TimeTrackingEntryAllocation.where(company_id: @source.company_id, time_tracking_source_id: @source.id,
        source_user_id: @identity[0], source_user_uuid: employee["source_user_uuid"], source_time_entry_id: @identity[1], line_key: @identity[2]).to_a
      raise ArgumentError, "The exact original allocation is missing or ambiguous; reconcile source history first" unless allocations.one?
      allocation = allocations.first
      resolver = PaidCorrectionTarget.new(allocation: allocation, source: @source, line: line)
      target = resolver.resolve
      origin = target[:origin]
      original = target[:target]
      validate_batch!(allocation.time_tracking_import)
      original_line = frozen_line(allocation.time_tracking_import, allocation)
      mapping = TimeTrackingEmployeeMapping.find_by(time_tracking_source_id: @source.id, source_user_uuid: employee["source_user_uuid"])
      rates = original.wage_rate_hours
      unless original_line && allocation.source_kind.in?(%w[current carryover]) && original.employment_type == "hourly" &&
        !original.voided? &&
        allocation.time_tracking_import.status == "applied" &&
        mapping&.employee_id == original.employee_id && mapping.source_user_id == @identity[0] &&
        original.employee.active? && original.employee.payroll_compensation_on(@import.pay_period.end_date).hourly? && original.employee.wage_rates_on(@import.pay_period.end_date).one? &&
        rates.size <= 1 && (rates.empty? || single_rate_hours_reconcile?(rates.first, original)) &&
        OriginalAllocationProof.earning_identity(line) == OriginalAllocationProof.earning_identity(original_line) &&
        line["original_work_date"] == original_line["original_work_date"] &&
        %w[total_hours regular_hours overtime_hours].all? { |key| allocation.public_send(key) == original_line[key].to_d }
        raise ArgumentError, "This correction needs review of original identity, category, rate or hours; automatic correction is unavailable"
      end
      original_proof = target[:original_proof]
      payment_proof = target[:payment_proof]
      unless allocation.regular_hours + line["regular_hours"].to_d >= 0 && allocation.overtime_hours + line["overtime_hours"].to_d >= 0
        raise ArgumentError, "Correction exceeds the original source line's REG/OT hours; review other days separately"
      end
      old_version = original_line["source_time_entry_version"]
      new_version = line["source_time_entry_version"]
      if old_version.present? || new_version.present?
        unless old_version.is_a?(Integer) && new_version.is_a?(Integer) && old_version >= 0 && new_version > old_version
          raise ArgumentError, "The exact source entry version is missing or does not advance the original frozen version"
        end
      end
      prior = PayrollItem.joins(:pay_period).where(correction_for_payroll_item_id: original.id).where(pay_periods: { status: "committed" }).financially_reportable
      raise ArgumentError, "An existing corrective payroll makes this line ambiguous; review cumulative corrections separately" if prior.exists?
      inputs = { hours_worked: original.hours_worked.to_d + line["regular_hours"].to_d,
        overtime_hours: original.overtime_hours.to_d + line["overtime_hours"].to_d }
      raise ArgumentError, "Correction exceeds the original paid hours" if inputs.values.any?(&:negative?)
      { employee: employee, line: line, allocation: allocation, original: original, inputs: inputs,
        original_proof: original_proof, payment_proof: payment_proof, origin: origin,
        target_proof: target[:evidence], target_resolver: resolver }
    rescue PayrollBatchPayloadValidator::Error, ConnectionIdentity::Error => e
      raise ArgumentError, e.message
    end

    def single_rate_hours_reconcile?(rate, original)
      id = rate["employee_wage_rate_id"].to_s
      id.match?(/\A[1-9]\d*\z/) && original.employee.employee_wage_rates.where(id: id.to_i).exists? &&
        rate["rate"].to_d == original.pay_rate.to_d &&
        { "regular_hours" => :hours_worked, "overtime_hours" => :overtime_hours,
          "holiday_hours" => :holiday_hours, "pto_hours" => :pto_hours }.all? do |key, field|
          rate[key].to_d == original.public_send(field).to_d
        end
    end

    def validate_batch!(import)
      PayrollBatchPayloadValidator.new(payload: import.raw_payload, start_date: import.start_date,
        end_date: import.end_date, expected_source: @source.connector.source_identifier).validate!
      identity = ConnectionIdentity.validate!(source: @source, payload: import.raw_payload)
      unless identity.source_instance_id == @source.expected_source_instance_id &&
        import.raw_payload.dig("export", "checksum") == import.external_batch_checksum &&
        import.raw_payload["batch_id"] == import.external_batch_id && import.source_payload_hash == import.external_batch_checksum
        raise ArgumentError, "Frozen batch provenance or source installation does not match"
      end
    rescue PayrollBatchPayloadValidator::Error, ConnectionIdentity::Error => e
      raise ArgumentError, e.message
    end

    def frozen_line(import, allocation)
      employee = Array(import.raw_payload["employees"]).find { |row| row["source_user_id"].to_s == allocation.source_user_id && row["source_user_uuid"] == allocation.source_user_uuid }
      Array(employee&.dig("adjustments")).find { |row| row["source_time_entry_id"].to_s == allocation.source_time_entry_id && row["line_key"].to_s == allocation.line_key }
    end

    def financial_preview(context)
      result = IssueCorrectivePaycheckService.new(original_pay_period: context[:original].pay_period,
        employee: context[:original].employee, corrected_inputs: context[:inputs], source_accounting_target: context[:target_resolver]).preview
      unless result[:deltas][:gross_pay].to_d.negative? && result[:deltas][:net_pay].to_d.negative? && !result[:meta][:will_generate_check]
        raise ArgumentError, "This line does not produce a negative accounting-only adjustment; review payroll manually"
      end
      result
    end

    def proof_digest(context, money)
      employee = context[:original].employee
      proof_on = @import.pay_period.end_date
      CanonicalPayload.checksum({ import: @import.attributes.slice("id", "pay_period_id", "external_batch_checksum", "source_payload_hash"),
        source: @source.attributes.slice("id", "company_id", "expected_source_instance_id", "connection_uuid", "remote_source_identifier", "base_url"),
        line: context[:line], original: context[:original].attributes, original_period: context[:original].pay_period.attributes.except(*PayPeriod::EVIDENCE_EXCLUDED_COLUMNS),
        original_batches_and_allocations: context[:original_proof], original_payment: context[:payment_proof],
        financial_succession: context[:target_proof],
        employee: PayrollCalculationContext.dated_employee_attributes(employee, proof_on),
        wage_rates: PayrollCalculationContext.dated_wage_rate_attributes(employee, proof_on),
        money: money, pay_date: @import.pay_period.pay_date.to_s }.deep_stringify_keys)
    end

    def verifier
      Rails.application.message_verifier(PURPOSE)
    end

    def receipt_payload(disposition, period, item, event_id)
      { batch_id: disposition.batch_id, event_id: event_id, status: "committed", occurred_at: disposition.created_at.iso8601(6),
        external_pay_period_id: period.id.to_s, external_payroll_item_id: item.id.to_s,
        source_time_entry_id: disposition.source_time_entry_id, source_user_uuid: disposition.source_user_uuid,
        contract_version: "2.0", source_line_key: disposition.line_key, source_kind: "correction",
        total_hours: disposition.total_hours.to_s, regular_hours: disposition.regular_hours.to_s, overtime_hours: disposition.overtime_hours.to_s,
        metadata: { accounting_only: true, correction_disposition_id: disposition.id.to_s,
          original_pay_period_id: item.correction_for_payroll_item.pay_period_id.to_s,
          original_payroll_item_id: item.correction_for_payroll_item_id.to_s,
          corrective_pay_period_id: period.id.to_s, corrective_payroll_item_id: item.id.to_s } }
    end
  end
end
