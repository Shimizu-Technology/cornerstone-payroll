# frozen_string_literal: true

module TimeTracking
  # Frozen allocations stay with their import owner. Financial links establish
  # the separately proven payment owner of the same complete frozen work union.
  class PaidCorrectionTarget
    EVIDENCE_VERSION = 2
    ITEM_OPERATIONAL_FIELDS = %w[updated_at check_date import_origin ytd_gross ytd_net ytd_withholding_tax
      ytd_social_security_tax ytd_medicare_tax ytd_retirement ytd_roth_retirement].freeze
    # The supplemental withholding override (#1057) changes only while a run
    # is a draft, so a paid target never carries a value evidence must prove;
    # evidence saved before those columns existed has no keys for them.
    SUPPLEMENTAL_WITHHOLDING_FIELDS = %w[supplemental_withholding_method supplemental_withholding_method_reason
      supplemental_withholding_method_set_by_id supplemental_withholding_method_set_at].freeze
    # The payday rule's scheduled_pay_date and pay_date_shift_reason describe
    # pay_date (already operational) and were added after evidence existed.
    PAYDAY_RULE_PERIOD_FIELDS = %w[scheduled_pay_date pay_date_shift_reason].freeze
    # Draft hours worksheet revision (#861) changes only while a run is edited
    # and was added after v1 evidence existed.
    WORKSHEET_DRAFT_PERIOD_FIELDS = %w[worksheet_revision].freeze
    PERIOD_OPERATIONAL_FIELDS = (%w[rollback_review_required updated_at pay_date tax_sync_status tax_sync_attempts
      tax_sync_idempotency_key tax_sync_last_error tax_synced_at] + SUPPLEMENTAL_WITHHOLDING_FIELDS + PAYDAY_RULE_PERIOD_FIELDS + WORKSHEET_DRAFT_PERIOD_FIELDS).freeze
    # v1 evidence predates rollback_review_required, and may predate any
    # later column group.
    # Certified payroll CP-1.3a columns, nil on every paycheck without certified
    # pay. Evidence written before they existed omits them, so an unset one
    # means the same as an absent one.
    CERTIFIED_ITEM_FIELDS = %w[certified_calculated_at certified_calculated_switch_id].freeze
    PERIOD_FIELDS_ADDED_AFTER_V1 = [ SUPPLEMENTAL_WITHHOLDING_FIELDS, PAYDAY_RULE_PERIOD_FIELDS, WORKSHEET_DRAFT_PERIOD_FIELDS ].freeze

    def initialize(allocation:, source:, line:)
      @allocation = allocation
      @source = source
      @line = line
    end

    def resolve
      origin = @allocation.payroll_item.reload
      proof = OriginalAllocationProof.new(payroll_item: origin, source: @source,
        source_user_id: @allocation.source_user_id, source_user_uuid: @allocation.verified_source_user_uuid).call
      allocations = proof.fetch(:allocations)
      links = TimeTrackingFinancialCorrectionLink.where(original_allocation_id: allocations.map(&:id)).order(:id).to_a
      chains = allocations.map { |row| chain_for(row, links.select { |link| link.original_allocation_id == row.id }) }
      paths = chains.map { |chain| chain.map { |link| [ link.predecessor_payroll_item_id, link.payroll_item_id ] } }
      raise ArgumentError, "Frozen work has mixed financial successors; review its whole allocation union" unless paths.uniq.one?
      chain = chains.first
      target = chain.last&.payroll_item || origin
      financial_proofs = chains.flatten.uniq(&:id).sort_by(&:id).map { |link| validate_link!(link) }
      chain.map(&:payroll_item).uniq(&:id).each do |item|
        unless FinancialCorrectionService.links_for(item).map(&:original_allocation_id).sort == allocations.map(&:id).sort
          raise ArgumentError, "Accepted successor does not cover the complete frozen work union"
        end
      end
      unless target.company_id == origin.company_id && target.employee_id == origin.employee_id &&
        target.hours_worked.to_d == allocations.sum(&:regular_hours) && target.overtime_hours.to_d == allocations.sum(&:overtime_hours) &&
        target.pay_rate.to_d == origin.pay_rate.to_d && target.employment_type == origin.employment_type &&
        target.timekeeping_context_snapshot == origin.timekeeping_context_snapshot &&
        (target.pay_period.can_issue_corrective_paycheck? || (chain.any? && target.pay_period.correction_run?))
        raise ArgumentError, "Current paid target has changed work, rate or payroll ownership"
      end
      payment = OriginalPaymentProof.call(target, financial_target: chain.any? ? self : nil)
      evidence = { "version" => EVIDENCE_VERSION, "origin_payroll_item_id" => origin.id, "target_payroll_item_id" => target.id,
        "origin_work" => proof.fetch(:evidence).deep_stringify_keys,
        "target" => without_unset_certified(target.attributes.except(*ITEM_OPERATIONAL_FIELDS)),
        "target_period" => target.pay_period.attributes.except(*PERIOD_OPERATIONAL_FIELDS),
        "target_tax_year" => target.pay_period.pay_date.year,
        "financial_links" => chains.flatten.uniq(&:id).sort_by(&:id).map { |link| link.attributes.except("company_id") },
        "financial_proofs" => financial_proofs.map(&:deep_stringify_keys),
        "current_payment" => payment.deep_stringify_keys }
      { origin: origin, target: target, original_proof: proof.fetch(:evidence), payment_proof: payment,
        evidence: JSON.parse(JSON.generate(CanonicalPayload.canonicalize(evidence))), linked: chain.any? }
    rescue FinancialCorrectionService::Error, Client::Error => e
      raise ArgumentError, e.message
    end

    # A posted disposition retains its issuance proof when ordinary clearing
    # history appends. Preview/confirmation still digest the complete live proof.
    def matches_saved_evidence?(stored)
      stored = stable_saved_evidence(stored)
      return false unless stored
      current = resolve.fetch(:evidence)
      saved_payment = stored["current_payment"]
      payment = current["current_payment"]
      if payment["method"] == "paper_check" && saved_payment.is_a?(Hash) && saved_payment["method"] == "paper_check"
        saved = saved_payment["reconciliation"]
        rows = payment.fetch("reconciliation")
        return false unless saved.is_a?(Array)
        appended = rows.drop(saved.length)
        unless rows.first(saved.length) == saved && appended.all? do |row|
          event = CheckReconciliationEvent.find_by(id: row.fetch("id"))
          event && event.event_type.in?(%w[cleared clearing_reversed]) && event.valid? && event.payroll_item_id == current["target_payroll_item_id"] &&
            event.check_number == payment["check_number"] && event.amount.to_d == current["target"]["net_pay"].to_d
        end
          return false
        end
        payment["reconciliation"] = saved
      end
      CanonicalPayload.checksum(current) == CanonicalPayload.checksum(stored)
    end

    # Called after the company lock: native succession, void and payment paths
    # serialize on these same periods/items. Lock proof rows before revalidation.
    def lock!
      origin = @allocation.payroll_item
      allocations = origin.time_tracking_entry_allocations.order(:id).to_a
      links = TimeTrackingFinancialCorrectionLink.where(original_allocation_id: allocations.map(&:id)).order(:id).lock.load
      item_ids = ([ origin.id ] + links.flat_map { |link| [ link.predecessor_payroll_item_id, link.payroll_item_id ] }).uniq
      period_ids = PayrollItem.where(id: item_ids).pluck(:pay_period_id)
      PayPeriod.where(id: period_ids).order(:id).lock.load
      PayrollItem.where(id: item_ids).order(:id).lock.load
      TimeTrackingImport.where(id: allocations.map(&:time_tracking_import_id)).order(:id).lock.load
      TimeTrackingEntryAllocation.where(id: allocations.map(&:id)).order(:id).lock.load
      CheckEvent.where(payroll_item_id: item_ids).order(:id).lock.load
      CheckReconciliationEvent.where(payroll_item_id: item_ids).order(:id).lock.load
      DirectDepositPaymentConfirmation.where(payroll_item_id: item_ids).order(:id).lock.load
      self
    end

    # This object, rather than an API-provided flag/hash, authorizes the narrow
    # negative accounting exception for a paid native correction run.
    def assert_for!(item, inputs)
      context = resolve
      frozen = Array(context[:original_proof][:allocations]).find { |row| row["id"] == @allocation.id }
      origin_line = OriginalAllocationProof.new(payroll_item: context[:origin], source: @source,
        source_user_id: @allocation.source_user_id, source_user_uuid: @allocation.verified_source_user_uuid).call[:lines]
        .find { |row| row["source_time_entry_id"].to_s == @allocation.source_time_entry_id && row["line_key"] == @allocation.line_key }
      unless frozen && origin_line && @line["source_time_entry_id"].to_s == @allocation.source_time_entry_id &&
        @line["line_key"] == @allocation.line_key && @line["original_work_date"] == @allocation.original_work_date.iso8601 &&
        OriginalAllocationProof.earning_identity(@line) == OriginalAllocationProof.earning_identity(origin_line) &&
        @line["source_time_entry_version"].is_a?(Integer) && origin_line["source_time_entry_version"].is_a?(Integer) &&
        @line["source_time_entry_version"] > origin_line["source_time_entry_version"] &&
        @allocation.regular_hours + @line["regular_hours"].to_d >= 0 && @allocation.overtime_hours + @line["overtime_hours"].to_d >= 0
        raise ArgumentError, "The accounting target requires exact frozen identity, category, version and bounded line hours"
      end
      expected = { hours_worked: item.hours_worked.to_d + @line.fetch("regular_hours").to_d,
        overtime_hours: item.overtime_hours.to_d + @line.fetch("overtime_hours").to_d }
      unless context[:target].id == item.id && inputs.keys.sort == expected.keys.sort &&
        inputs.all? { |key, value| value.to_d == expected.fetch(key) && value.to_d >= 0 } &&
        @line["source_kind"] == "correction" && @line["total_hours"].to_d.negative? &&
        @line["total_hours"].to_d == @line["regular_hours"].to_d + @line["overtime_hours"].to_d &&
        %w[total_hours regular_hours overtime_hours].all? { |key| @line[key].to_d.finite? } &&
        @line["regular_hours"].to_d <= 0 && @line["overtime_hours"].to_d <= 0
        raise ArgumentError, "Only the proven exact negative Source work adjustment can correct this paid target"
      end
      context
    end

    private

    # Legacy v1 is projected in memory only. Require its complete original
    # column coverage before excluding the documented operational values.
    def stable_saved_evidence(stored)
      return nil unless stored.is_a?(Hash) && stored["target"].is_a?(Hash) && stored["target_period"].is_a?(Hash)
      return nil unless stored["version"].is_a?(Integer)
      normalized = stored.deep_dup
      normalized["target"] = without_unset_certified(normalized["target"])
      item_columns = PayrollItem.column_names - CERTIFIED_ITEM_FIELDS + (CERTIFIED_ITEM_FIELDS & normalized["target"].keys)
      case stored["version"]
      when EVIDENCE_VERSION
        return nil unless stored["target_tax_year"].is_a?(Integer)
        return nil unless normalized["target"].keys.sort == (item_columns - ITEM_OPERATIONAL_FIELDS).sort &&
          stored["target_period"].keys.sort == (PayPeriod.column_names - PERIOD_OPERATIONAL_FIELDS).sort
      when 1
        return nil if stored.key?("target_tax_year")
        return nil unless [ item_columns.sort, (item_columns - %w[import_origin]).sort ].include?(normalized["target"].keys.sort) &&
          (0..PERIOD_FIELDS_ADDED_AFTER_V1.size).flat_map { |n| PERIOD_FIELDS_ADDED_AFTER_V1.combination(n).to_a }
            .map { |groups| (PayPeriod.column_names - %w[rollback_review_required] - groups.flatten).sort }
            .include?(stored["target_period"].keys.sort)
        normalized["version"] = EVIDENCE_VERSION
        normalized["target_tax_year"] = Date.iso8601(stored["target_period"].fetch("pay_date")).year
        normalized["target"] = normalized["target"].except(*ITEM_OPERATIONAL_FIELDS)
        normalized["target_period"] = normalized["target_period"].except(*PERIOD_OPERATIONAL_FIELDS)
      else
        return nil
      end
      strip_child_company_ids!(normalized)
      normalized
    rescue Date::Error, TypeError, KeyError
      nil
    end

    # Some evidence was written during the expand with a nil or populated
    # company_id. Ignore it only on the denormalized child rows.
    def strip_child_company_ids!(evidence)
      Array(evidence["financial_links"]).each { |row| strip_company_id!(row) }
      Array(evidence["financial_proofs"]).each { |proof| strip_company_id!(proof["link"]) if proof.is_a?(Hash) }
      work = evidence["origin_work"]
      Array(work["native_earnings"]).each { |row| strip_company_id!(row) } if work.is_a?(Hash)
      payment = evidence["current_payment"]
      return unless payment.is_a?(Hash)

      strip_company_id!(payment["confirmation"])
      Array(payment["events"]).each { |event| strip_company_id!(event) }
    end

    def without_unset_certified(attributes)
      attributes.reject { |key, value| CERTIFIED_ITEM_FIELDS.include?(key) && value.nil? }
    end

    def strip_company_id!(row)
      row.delete("company_id") if row.is_a?(Hash)
    end

    def chain_for(allocation, links)
      owner = allocation.payroll_item_id
      chain = []
      seen = [ owner ]
      loop do
        successors = links.select { |link| link.predecessor_payroll_item_id == owner }
        break if successors.empty?
        raise ArgumentError, "Financial successor is ambiguous" unless successors.one?
        link = successors.first
        raise ArgumentError, "Financial successor is pending Source confirmation" unless link.accepted?
        raise ArgumentError, "Financial succession contains a cycle" if seen.include?(link.payroll_item_id)
        chain << link
        owner = link.payroll_item_id
        seen << owner
      end
      raise ArgumentError, "Financial succession contains disconnected or foreign ownership" unless chain.size == links.size
      chain
    end

    def validate_link!(link)
      unless link.valid? && link.payroll_item.financial_correction_origin_item_id == link.predecessor_payroll_item_id &&
        link.payload.dig("obligation_correction", "predecessor", "external_pay_period_id") == link.predecessor_payroll_item.pay_period_id.to_s
        raise ArgumentError, "Financial successor ancestry or immutable command proof changed"
      end
      FinancialCorrectionService.new(pay_period: link.payroll_item.pay_period).accepted_chain_proof!(link)
    end
  end
end
