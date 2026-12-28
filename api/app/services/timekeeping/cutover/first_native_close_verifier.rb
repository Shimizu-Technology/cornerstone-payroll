# frozen_string_literal: true

require "bigdecimal"
require "bigdecimal/util"
require "digest"
require "json"
require "set"

module Timekeeping
  module Cutover
    # Dark-gated, strictly read-only verifier for the first native payroll close
    # (Phase 4 slice p4.05, Issue #896).
    #
    # All database reads execute inside a single REPEATABLE READ + READ ONLY
    # transaction wrapped in ActiveRecord::Base.while_preventing_writes so the
    # verifier can never mutate state or observe torn snapshots.
    #
    # Verifies five fail-closed gates with zero DB writes, zero outbound side
    # effects, and strictly zero PII in any output:
    #   a) Boundary & native-source ownership (`pay_period.start_date >= native_effective_on`,
    #      genuine `NativeTimePayApplication` + active covering `NativeTimePayAuthorization`,
    #      verified native `PayrollTimeAllocation` linkage, zero external imports/allocations
    #      or manual allocations across any live company period claiming `>= native_effective_on`,
    #      allowing only explicitly bounded pre-boundary legacy carryover/correction allocations
    #      with a unique paying path).
    #   b) Spanning-workweek regular/OT reconciliation across `native_effective_on` using
    #      authoritative prior-week legacy hours + native hours in BigDecimal to exact
    #      hundredths (fails closed with `missing_spanning_workweek_evidence` whenever
    #      `native_effective_on` falls mid-workweek and authoritative prior-week evidence
    #      is absent or omits any nonexempt hourly worker with spanning native hours).
    #   c) Independent BigDecimal gross pay, taxes, deductions, net pay, and unique 1:1
    #      carried legacy-adjustment money reconciliation down to $0.00 unexplained diff.
    #   d) Fresh approval on the final payable revision (no fallback to stale seals) and
    #      stale-commit/release hold via `PayrollSourceSeal` / `PayrollSourceFreshness`,
    #      failing closed with `stale_approval_after_correction` unless covered by a
    #      verified, approved, timely, single-payer `PayrollLateCorrectionDisposition`
    #      whose target pay date meets its deadline even after commitment.
    #   e) Authoritative DB dated, method-appropriate on-time delivery or settlement
    #      evidence for every payable `PayrollItem` (paper check `CheckEvent` delivery
    #      with validated void/replacement/reprint chains and reconciliation status, or
    #      ACH `DirectDepositPaymentConfirmation` settlement date) on or before
    #      `delivery_deadline` (default `pay_period.pay_date`), with `as_of` capped at
    #      business today.
    #
    # Emits a deterministic, canonical zero-PII JSON-compatible Hash with a SHA-256
    # `report_sha256`, `passed`, `on_time_delivery_verified`, and `blockers`.
    class FirstNativeCloseVerifier
      SCHEMA_VERSION = 1
      VERIFIER_KEY = "timekeeping.cutover.first_native_close"
      STAGES = %w[close pre_commit].freeze
      ZERO = BigDecimal("0")
      OVERTIME_MULTIPLIER = BigDecimal("1.5")
      ALLOWED_LEGACY_SOURCE_KINDS = %w[carryover correction].freeze
      ALLOWED_ADJUSTMENT_KINDS = %w[
        any carryover_hours taxable_addition non_taxable_addition pre_tax_deduction post_tax_deduction
      ].freeze
      ALLOWED_DELIVERY_METHODS = Employee::PAYMENT_DELIVERY_METHODS
      ALLOWED_EVIDENCE_TYPES = (CheckEvent::DELIVERY_EVIDENCE_TYPES + %w[ach_settlement check_delivery]).uniq.freeze
      ALLOWED_REMEDIATION_CODES = %w[
        bank_holiday_delay
        courier_delay
        replacement_check_issued
        ach_return_reissued
        employee_pickup_delay
        statutory_penalty_paid
        approved_operator_remediation
      ].freeze
      ALLOWED_FENCE_STATES = %w[legacy_only activating_native native_active rolling_back_to_legacy].freeze
      DEFAULT_WEEKLY_OT_HOURS = BigDecimal("40")
      DEFAULT_WORKWEEK_START_WEEKDAY = 0 # Sunday

      def self.call(**kwargs)
        new(**kwargs).call
      end

      def initialize(
        company:,
        pay_period:,
        native_effective_on:,
        spanning_workweek_evidence: nil,
        legacy_adjustments: nil,
        delivery_evidence: nil,
        stage: "close",
        as_of: nil,
        delivery_deadline: nil
      )
        @company = validate_company!(company)
        @pay_period = validate_pay_period!(pay_period, @company)
        @native_effective_on = parse_date!(native_effective_on, "native_effective_on")
        @spanning_workweek_evidence_input = spanning_workweek_evidence
        @legacy_adjustments_input = legacy_adjustments
        @delivery_evidence_input = delivery_evidence
        @stage = validate_stage!(stage)
        @business_today = PayrollBusinessClock.today
        @requested_as_of = as_of.nil? ? @business_today : parse_date!(as_of, "as_of")
        @as_of = [ @requested_as_of, @business_today ].min
        @delivery_deadline = if delivery_deadline.nil?
          @pay_period.pay_date
        else
          parse_date!(delivery_deadline, "delivery_deadline")
        end
        @blockers = []
      end

      def call
        ApplicationRecord.uncached do
          read_snapshot { run_verification }
        end
      end

      alias verify call

      private

      # Always enforce ActiveRecord::Base.while_preventing_writes — even when a
      # caller already owns an outer transaction. When no outer transaction is
      # open, also enforce REPEATABLE READ + SET TRANSACTION READ ONLY at the
      # PostgreSQL layer so every read sees a single immutable snapshot.
      def read_snapshot
        if ApplicationRecord.connection.open_transactions.zero?
          ApplicationRecord.transaction(isolation: :repeatable_read) do
            ApplicationRecord.connection.execute("SET TRANSACTION READ ONLY")
            ActiveRecord::Base.while_preventing_writes { yield }
          end
        else
          ActiveRecord::Base.while_preventing_writes { yield }
        end
      end

      def run_verification
        @blockers = []
        @pay_period = PayPeriod.find_by!(id: @pay_period.id, company_id: @company.id)
        @delivery_deadline ||= @pay_period.pay_date
        @active_items = load_active_items
        @payable_items = @active_items.select { |item| item.net_pay.to_d.positive? }
        @zero_net_items = @active_items.reject { |item| item.net_pay.to_d.positive? }

        check_as_of_not_in_future
        check_pay_period_payable_eligibility
        fence_report = check_period_ownership_fence
        boundary_report = check_boundary_and_native_ownership
        spanning_report = check_spanning_workweek_reconciliation(boundary_report)
        money_report = check_money_reconciliation(boundary_report)
        approval_report = check_approval_freshness
        delivery_report = check_delivery_evidence

        sorted_blockers = sort_blockers(@blockers)
        on_time_delivery_verified = delivery_report.fetch("on_time_delivery_verified")

        body = canonicalize(
          "schema_version" => SCHEMA_VERSION,
          "verifier" => VERIFIER_KEY,
          "read_only" => true,
          "stage" => @stage,
          "passed" => sorted_blockers.empty?,
          "on_time_delivery_verified" => on_time_delivery_verified,
          "company_id" => @company.id,
          "pay_period_id" => @pay_period.id,
          "pay_period" => {
            "cycle" => @pay_period.cycle,
            "end_date" => @pay_period.end_date.iso8601,
            "pay_date" => @pay_period.pay_date&.iso8601,
            "run_purpose" => @pay_period.run_purpose,
            "start_date" => @pay_period.start_date.iso8601,
            "status" => @pay_period.status
          },
          "native_effective_on" => @native_effective_on.iso8601,
          "as_of" => @as_of.iso8601,
          "delivery_deadline" => @delivery_deadline&.iso8601,
          "fence_checked" => fence_report.fetch("fence_checked"),
          "checks" => {
            "approval_freshness" => approval_report,
            "boundary_ownership" => boundary_report.except("_allowed_carryover_by_item"),
            "delivery_evidence" => delivery_report,
            "money_reconciliation" => money_report,
            "period_ownership_fence" => fence_report,
            "spanning_workweek" => spanning_report
          },
          "summary" => {
            "blocker_count" => sorted_blockers.size,
            "blocker_codes" => sorted_blockers.map { |b| b.fetch("code") }.uniq.sort,
            "active_item_count" => @active_items.size,
            "payable_item_count" => @payable_items.size,
            "zero_net_item_count" => @zero_net_items.size,
            "total_regular_hours" => fmt_dec(@active_items.sum(ZERO) { |i| i.hours_worked.to_d }),
            "total_overtime_hours" => fmt_dec(@active_items.sum(ZERO) { |i| i.overtime_hours.to_d }),
            "total_gross_pay" => money_report.dig("totals", "gross_pay"),
            "total_taxes" => money_report.dig("totals", "taxes"),
            "total_non_tax_deductions" => money_report.dig("totals", "non_tax_deductions"),
            "total_deductions" => money_report.dig("totals", "deductions"),
            "total_net_pay" => money_report.dig("totals", "net_pay"),
            "total_legacy_adjustments" => money_report.dig("totals", "legacy_adjustments_applied")
          },
          "blockers" => sorted_blockers
        )

        report_sha256 = Digest::SHA256.hexdigest(JSON.generate(body))
        body.merge("report_sha256" => report_sha256)
      end

      def validate_company!(company)
        raise ArgumentError, "company must be a persisted Company" unless company.is_a?(Company) && company.persisted?

        company
      end

      def validate_pay_period!(pay_period, company)
        unless pay_period.is_a?(PayPeriod) && pay_period.persisted? && pay_period.company_id == company.id
          raise ArgumentError, "pay_period must be a persisted PayPeriod belonging to company"
        end

        pay_period
      end

      def validate_stage!(stage)
        value = stage.to_s
        raise ArgumentError, "stage must be one of: #{STAGES.join(', ')}" unless STAGES.include?(value)

        value
      end

      def parse_date!(value, field_name)
        return value if value.is_a?(Date) && !value.is_a?(DateTime)

        str = value.to_s.strip
        raise ArgumentError, "#{field_name} must be an ISO-8601 date (YYYY-MM-DD)" unless str.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        Date.iso8601(str)
      rescue Date::Error
        raise ArgumentError, "#{field_name} must be a valid ISO-8601 date (YYYY-MM-DD)"
      end

      # Strict decimal parser: rejects binary Float inputs so money and hours
      # stay exact in BigDecimal.
      def parse_strict_decimal(value)
        return nil if value.nil? || value.is_a?(Float)
        return value if value.is_a?(BigDecimal) && value.finite?
        return BigDecimal(value) if value.is_a?(Integer)
        return nil unless value.is_a?(String)

        str = value.strip
        return nil unless str.match?(/\A-?\d+(?:\.\d+)?\z/)

        decimal = BigDecimal(str, exception: false)
        decimal&.finite? ? decimal : nil
      end

      # Internal helper for DB JSONB values: converts persisted numeric/string
      # JSONB values via exact decimal string conversion without float arithmetic.
      def parse_stored_decimal(value)
        return ZERO if value.nil?
        return value if value.is_a?(BigDecimal) && value.finite?
        return BigDecimal(value) if value.is_a?(Integer)

        decimal = BigDecimal(value.to_s, exception: false)
        decimal&.finite? ? decimal : ZERO
      end

      def parse_int!(value)
        return value if value.is_a?(Integer)
        raise ArgumentError, "expected positive integer" unless value.is_a?(String) && value.strip.match?(/\A\d+\z/)

        Integer(value.strip, 10)
      end

      def line_amount(value)
        parse_stored_decimal(value).round(2, :half_up)
      end

      # Pure-string BigDecimal formatting to exact hundredths (rejects binary
      # Float inputs and never formats through printf float conversion).
      def fmt_dec(value)
        raise ArgumentError, "float value not permitted in decimal formatting" if value.is_a?(Float)

        bd = case value
        when nil then ZERO
        when BigDecimal then value
        when Integer then BigDecimal(value)
        when String
          parsed = parse_strict_decimal(value)
          raise ArgumentError, "invalid decimal string" if parsed.nil?
          parsed
        else
          raise ArgumentError, "expected exact decimal value"
        end
        rounded = bd.round(2, :half_up)
        str = rounded.to_s("F")
        integer_part, fractional_part = str.split(".", 2)
        "#{integer_part}.#{(fractional_part || '').ljust(2, '0')[0, 2]}"
      end

      def add_blocker(check:, code:, employee_id: nil, payroll_item_id: nil, details: {})
        @blockers << {
          "check" => check.to_s,
          "code" => code.to_s,
          "employee_id" => employee_id,
          "payroll_item_id" => payroll_item_id,
          "details" => canonicalize(details)
        }
      end

      def sort_blockers(blockers)
        blockers.sort_by do |row|
          [
            row.fetch("code"),
            row.fetch("check"),
            row["employee_id"].to_i,
            row["payroll_item_id"].to_i,
            JSON.generate(row.fetch("details"))
          ]
        end
      end

      def canonicalize(value)
        case value
        when Hash
          value.each_with_object({}) { |(k, v), acc| acc[k.to_s] = canonicalize(v) }.sort.to_h
        when Array
          value.map { |entry| canonicalize(entry) }
        when BigDecimal
          fmt_dec(value)
        when Date
          value.iso8601
        when Time, ActiveSupport::TimeWithZone
          value.utc.iso8601(6)
        else
          value
        end
      end

      def load_active_items
        legacy_empty_ids = PayrollItemLegacyDisposition.where(company_id: @company.id)
          .where(payroll_item_id: PayrollItem.where(pay_period_id: @pay_period.id).select(:id))
          .pluck(:payroll_item_id)
          .to_set

        @pay_period.payroll_items
          .where(payroll_reversed_at: nil)
          .includes(
            :payroll_item_earnings,
            :payroll_item_deductions,
            :payroll_item_field_entries,
            :direct_deposit_payment_confirmation,
            :check_events,
            :check_reconciliation_events,
            payroll_time_allocations: :daily_time_record,
            time_tracking_entry_allocations: :time_tracking_import,
            time_tracking_manual_allocations: :time_tracking_source
          )
          .order(:employee_id, :id)
          .reject { |item| legacy_empty_ids.include?(item.id) }
      end

      def check_as_of_not_in_future
        return if @requested_as_of <= @business_today

        add_blocker(
          check: "delivery_evidence",
          code: "future_as_of_date",
          details: {
            "requested_as_of" => @requested_as_of.iso8601,
            "business_today" => @business_today.iso8601
          }
        )
      end

      def check_pay_period_payable_eligibility
        reasons = []
        reasons << "voided" if @pay_period.voided?
        reasons << "parallel_run" if @pay_period.parallel_run?
        reasons << "retired_history" if @pay_period.retired_history?
        reasons << "test_workspace" if @pay_period.test_workspace_role.present?
        return if reasons.empty?

        add_blocker(
          check: "boundary_ownership",
          code: "pay_period_not_payable",
          details: { "reasons" => reasons.sort }
        )
      end

      # Exact p3.16 (#889 / PR #1116) TimekeepingPeriodOwnershipFence contract:
      # one row per company with `company_id`, `state`, `native_effective_on`,
      # `activation_generation`, `time_tracking_source_id`.
      #
      # Fails closed (`fence_not_deployed`) when the model/table is absent so
      # live close sign-off never silently skips fence verification (matches p4.01).
      # When deployed, requires `state == "native_active"`, exact `native_effective_on`,
      # positive integer `activation_generation`, and non-nil `time_tracking_source_id`
      # matching the company's external source when present.
      def check_period_ownership_fence
        unless defined?(::TimekeepingPeriodOwnershipFence)
          add_blocker(
            check: "period_ownership_fence",
            code: "fence_not_deployed",
            details: { "status" => "not_present" }
          )
          return {
            "available" => false,
            "fence_checked" => false,
            "status" => "not_present",
            "fence_id" => nil,
            "state" => nil,
            "native_effective_on" => nil,
            "activation_generation" => nil,
            "time_tracking_source_id" => nil
          }
        end

        fence_class = ::TimekeepingPeriodOwnershipFence
        unless fence_class.respond_to?(:table_exists?) && fence_class.table_exists?
          add_blocker(
            check: "period_ownership_fence",
            code: "fence_not_deployed",
            details: { "status" => "table_absent" }
          )
          return {
            "available" => true,
            "fence_checked" => false,
            "status" => "table_absent",
            "fence_id" => nil,
            "state" => nil,
            "native_effective_on" => nil,
            "activation_generation" => nil,
            "time_tracking_source_id" => nil
          }
        end

        fence = fence_class.find_by(company_id: @company.id)
        if fence.nil?
          add_blocker(
            check: "period_ownership_fence",
            code: "period_ownership_fence_conflict",
            details: { "reason" => "fence_missing" }
          )
          return {
            "available" => true,
            "fence_checked" => true,
            "status" => "conflict",
            "fence_id" => nil,
            "state" => nil,
            "native_effective_on" => nil,
            "activation_generation" => nil,
            "time_tracking_source_id" => nil
          }
        end

        raw_state = fence.state.to_s
        safe_state = ALLOWED_FENCE_STATES.include?(raw_state) ? raw_state : "unknown"
        fence_effective_on = fence.native_effective_on&.to_date
        generation = fence.activation_generation
        source_id = fence.time_tracking_source_id
        company_source_ids = TimeTrackingSource.where(company_id: @company.id).order(:id).pluck(:id)
        active_source_id = TimeTrackingSource.active.where(company_id: @company.id).pick(:id)

        state_ok = safe_state == "native_active"
        date_ok = fence_effective_on == @native_effective_on
        generation_ok = generation.is_a?(Integer) && generation.positive?

        reasons = []
        reasons << "fence_not_native_active" unless state_ok
        reasons << "fence_native_effective_on_mismatch" unless date_ok
        reasons << "invalid_activation_generation" unless generation_ok

        if source_id.nil?
          if !@company.demo? || company_source_ids.any?
            reasons << "missing_time_tracking_source_binding"
          end
        elsif !source_id.is_a?(Integer) || !source_id.positive?
          reasons << "invalid_time_tracking_source_binding"
        elsif !company_source_ids.include?(source_id)
          reasons << "time_tracking_source_not_found_for_company"
        elsif active_source_id.present? && source_id != active_source_id
          reasons << "time_tracking_source_mismatch"
        end

        if reasons.any?
          add_blocker(
            check: "period_ownership_fence",
            code: "period_ownership_fence_conflict",
            details: {
              "fence_id" => fence.id,
              "state" => safe_state,
              "fence_native_effective_on" => fence_effective_on&.iso8601,
              "expected_native_effective_on" => @native_effective_on.iso8601,
              "activation_generation" => generation,
              "time_tracking_source_id" => source_id,
              "reason" => reasons.first,
              "reasons" => reasons
            }
          )
        end

        {
          "available" => true,
          "fence_checked" => true,
          "status" => reasons.empty? ? "passed" : "conflict",
          "fence_id" => fence.id,
          "state" => safe_state,
          "native_effective_on" => fence_effective_on&.iso8601,
          "activation_generation" => generation,
          "time_tracking_source_id" => source_id
        }
      end

      # Gate (a): Boundary & native-source ownership check.
      def check_boundary_and_native_ownership
        boundary_ok = @pay_period.start_date >= @native_effective_on
        unless boundary_ok
          add_blocker(
            check: "boundary_ownership",
            code: "pay_period_before_native_effective_on",
            details: {
              "native_effective_on" => @native_effective_on.iso8601,
              "pay_period_start_date" => @pay_period.start_date.iso8601
            }
          )
        end

        latest_application = NativeTimePayApplication.where(company_id: @company.id, pay_period_id: @pay_period.id)
          .order(:id).last
        authorization = latest_application&.native_time_pay_authorization
        authorization_valid = if latest_application
          authorization.present? && authorization.company_id == @company.id &&
            authorization.covers?(@pay_period.start_date, @pay_period.end_date)
        end

        if latest_application && !authorization_valid
          add_blocker(
            check: "boundary_ownership",
            code: "native_authorization_invalid",
            details: {
              "native_time_pay_application_id" => latest_application.id,
              "native_time_pay_authorization_id" => latest_application.native_time_pay_authorization_id
            }
          )
        end

        applied_employee_ids = if latest_application
          latest_application.lines
            .select { |line| line["outcome"].in?(%w[applied unchanged]) }
            .filter_map { |line| line["employee_id"] }
            .to_set
        else
          Set.new
        end

        # Check ALL live company periods for any applied regular external TimeTrackingImport
        # claiming dates >= native_effective_on.
        company_imports = TimeTrackingImport.joins(:pay_period)
          .where(company_id: @company.id, status: "applied")
          .where(pay_periods: { parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where.not(pay_periods: { status: "retired_history" })
          .where("time_tracking_imports.end_date >= :boundary OR time_tracking_imports.fetch_end_date >= :boundary",
            boundary: @native_effective_on)
          .order(:id).to_a

        disallowed_import_ids = []
        company_imports.each do |imp|
          next if imp.supplemental_batch?

          disallowed_import_ids << imp.id
          add_blocker(
            check: "boundary_ownership",
            code: "external_batch_claims_native_time",
            details: {
              "pay_period_id" => imp.pay_period_id,
              "time_tracking_import_id" => imp.id,
              "import_start_date" => imp.start_date.iso8601,
              "import_end_date" => imp.end_date.iso8601,
              "fetch_end_date" => imp.fetch_end_date.iso8601
            }
          )
        end

        # Check ALL live company periods (excluding this period, handled per-item below)
        # for external entry allocations claiming original_work_date >= native_effective_on.
        cross_period_external_claims = TimeTrackingEntryAllocation.joins(:pay_period, :payroll_item)
          .where(company_id: @company.id)
          .where("time_tracking_entry_allocations.original_work_date >= ?", @native_effective_on)
          .where(payroll_items: { payroll_reversed_at: nil })
          .where(pay_periods: { parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where.not(pay_periods: { status: "retired_history" })
          .where.not(pay_period_id: @pay_period.id)
          .order(:id)
          .pluck(:id, :pay_period_id, :employee_id, :original_work_date)

        cross_period_external_claims.each do |alloc_id, other_period_id, emp_id, work_date|
          add_blocker(
            check: "boundary_ownership",
            code: "external_batch_claims_native_time",
            employee_id: emp_id,
            details: {
              "other_pay_period_id" => other_period_id,
              "time_tracking_entry_allocation_id" => alloc_id,
              "original_work_date" => work_date.iso8601
            }
          )
        end

        # Check ALL live company periods (excluding this period, handled per-item below)
        # for non-voided manual allocations claiming original_work_date >= native_effective_on.
        cross_period_manual_claims = TimeTrackingManualAllocation.not_voided.joins(:pay_period, :payroll_item)
          .where(company_id: @company.id)
          .where("time_tracking_manual_allocations.original_work_date >= ?", @native_effective_on)
          .where(payroll_items: { payroll_reversed_at: nil })
          .where(pay_periods: { parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where.not(pay_periods: { status: "retired_history" })
          .where.not(pay_period_id: @pay_period.id)
          .order(:id)
          .pluck(:id, :pay_period_id, :employee_id, :original_work_date)

        cross_period_manual_claims.each do |alloc_id, other_period_id, emp_id, work_date|
          add_blocker(
            check: "boundary_ownership",
            code: "external_allocation_on_or_after_native_boundary",
            employee_id: emp_id,
            details: {
              "other_pay_period_id" => other_period_id,
              "time_tracking_manual_allocation_id" => alloc_id,
              "original_work_date" => work_date.iso8601
            }
          )
        end

        # Inspect allocations on each active item in this pay period.
        allowed_carryover_by_item = {}
        native_linked_item_count = 0
        hourly_with_hours_count = 0
        hourly_with_native_hours_count = 0
        allowed_legacy_allocation_count = 0

        @active_items.each do |item|
          native_allocs = item.payroll_time_allocations.select { |a| a.ledger_key == PayrollTimeAllocation::NATIVE_CLOCK }
          native_allocs.each do |alloc|
            if alloc.work_date < @native_effective_on
              add_blocker(
                check: "boundary_ownership",
                code: "native_allocation_before_boundary",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: {
                  "payroll_time_allocation_id" => alloc.id,
                  "work_date" => alloc.work_date.iso8601,
                  "native_effective_on" => @native_effective_on.iso8601
                }
              )
            end
          end

          item_entry_allocs = item.time_tracking_entry_allocations.to_a
          item_manual_allocs = item.time_tracking_manual_allocations.reject { |a| a.status == "voided" }

          allowed_reg = ZERO
          allowed_ot = ZERO
          allowed_entry_ids = []
          allowed_manual_ids = []

          item_entry_allocs.each do |alloc|
            if alloc.original_work_date >= @native_effective_on
              add_blocker(
                check: "boundary_ownership",
                code: "external_allocation_on_or_after_native_boundary",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: {
                  "time_tracking_entry_allocation_id" => alloc.id,
                  "original_work_date" => alloc.original_work_date.iso8601,
                  "source_kind" => safe_enum(alloc.source_kind, TimeTrackingEntryAllocation::SOURCE_KINDS)
                }
              )
              next
            end

            unless ALLOWED_LEGACY_SOURCE_KINDS.include?(alloc.source_kind)
              add_blocker(
                check: "boundary_ownership",
                code: "external_regular_allocation_in_native_period",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: {
                  "time_tracking_entry_allocation_id" => alloc.id,
                  "source_kind" => safe_enum(alloc.source_kind, TimeTrackingEntryAllocation::SOURCE_KINDS),
                  "original_work_date" => alloc.original_work_date.iso8601
                }
              )
              next
            end

            if duplicate_external_entry_paying_path?(alloc)
              add_blocker(
                check: "boundary_ownership",
                code: "duplicate_legacy_paying_path",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: {
                  "time_tracking_entry_allocation_id" => alloc.id,
                  "original_work_date" => alloc.original_work_date.iso8601,
                  "source_kind" => safe_enum(alloc.source_kind, TimeTrackingEntryAllocation::SOURCE_KINDS)
                }
              )
              next
            end

            allowed_reg += alloc.regular_hours.to_d
            allowed_ot += alloc.overtime_hours.to_d
            allowed_entry_ids << alloc.id
            allowed_legacy_allocation_count += 1
          end

          item_manual_allocs.each do |alloc|
            if alloc.original_work_date >= @native_effective_on
              add_blocker(
                check: "boundary_ownership",
                code: "external_allocation_on_or_after_native_boundary",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: {
                  "time_tracking_manual_allocation_id" => alloc.id,
                  "original_work_date" => alloc.original_work_date.iso8601
                }
              )
              next
            end

            if duplicate_manual_allocation_paying_path?(alloc)
              add_blocker(
                check: "boundary_ownership",
                code: "duplicate_legacy_paying_path",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: {
                  "time_tracking_manual_allocation_id" => alloc.id,
                  "original_work_date" => alloc.original_work_date.iso8601
                }
              )
              next
            end

            allowed_reg += alloc.regular_hours.to_d
            allowed_ot += alloc.overtime_hours.to_d
            allowed_manual_ids << alloc.id
            allowed_legacy_allocation_count += 1
          end

          allowed_carryover_by_item[item.id] = {
            regular_hours: allowed_reg.round(2),
            overtime_hours: allowed_ot.round(2),
            entry_allocation_ids: allowed_entry_ids.sort,
            manual_allocation_ids: allowed_manual_ids.sort
          }

          has_native_allocs = native_allocs.any?
          has_native_markers = item.hours_source_key == Timekeeping::NativePayApply::SOURCE_KEY &&
            item.timekeeping_source == Timekeeping::NativePayApply::TIMEKEEPING_SOURCE
          in_application = applied_employee_ids.include?(item.employee_id)
          has_verified_native_linkage = latest_application.present? && in_application && has_native_allocs && has_native_markers
          native_linked_item_count += 1 if has_verified_native_linkage

          next unless item.hourly?

          total_worked_and_ot = item.hours_worked.to_d + item.overtime_hours.to_d
          next unless total_worked_and_ot.positive?

          hourly_with_hours_count += 1
          carryover_total = allowed_reg + allowed_ot
          purely_legacy_carryover = carryover_total.positive? && total_worked_and_ot == carryover_total
          next if purely_legacy_carryover

          hourly_with_native_hours_count += 1

          unless has_verified_native_linkage
            if item.hours_source_key.present? && item.hours_source_key != Timekeeping::NativePayApply::SOURCE_KEY
              add_blocker(
                check: "boundary_ownership",
                code: "unverified_non_native_hours_source",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: { "has_native_source_key" => false }
              )
            elsif latest_application.nil?
              add_blocker(
                check: "boundary_ownership",
                code: "missing_native_time_application",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: { "has_native_allocations" => has_native_allocs }
              )
            else
              add_blocker(
                check: "boundary_ownership",
                code: "missing_native_time_linkage",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: {
                  "in_native_time_pay_application" => in_application,
                  "has_native_allocations" => has_native_allocs,
                  "has_native_markers" => has_native_markers
                }
              )
            end
          end
        end

        if hourly_with_native_hours_count.positive? && latest_application.nil?
          add_blocker(
            check: "boundary_ownership",
            code: "missing_native_time_application",
            details: { "hourly_items_with_native_hours_count" => hourly_with_native_hours_count }
          )
        end

        {
          "passed" => @blockers.none? { |b| b["check"] == "boundary_ownership" },
          "pay_period_on_or_after_boundary" => boundary_ok,
          "native_time_pay_application_id" => latest_application&.id,
          "native_time_pay_authorization_id" => authorization&.id,
          "native_authorization_valid" => authorization_valid,
          "native_linked_item_count" => native_linked_item_count,
          "hourly_items_with_hours_count" => hourly_with_hours_count,
          "disallowed_external_import_ids" => disallowed_import_ids.sort,
          "cross_period_external_claim_count" => cross_period_external_claims.size,
          "cross_period_manual_claim_count" => cross_period_manual_claims.size,
          "allowed_legacy_carryover_allocation_count" => allowed_legacy_allocation_count,
          "_allowed_carryover_by_item" => allowed_carryover_by_item
        }
      end

      def duplicate_external_entry_paying_path?(alloc)
        TimeTrackingEntryAllocation.joins(:pay_period, :payroll_item)
          .where(
            company_id: @company.id,
            time_tracking_source_id: alloc.time_tracking_source_id,
            source_time_entry_id: alloc.source_time_entry_id,
            line_key: alloc.line_key
          )
          .where.not(pay_period_id: @pay_period.id)
          .where(payroll_items: { payroll_reversed_at: nil })
          .where(pay_periods: { parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where.not(pay_periods: { status: "retired_history" })
          .exists?
      end

      def duplicate_manual_allocation_paying_path?(alloc)
        other_manual = TimeTrackingManualAllocation.not_voided.joins(:pay_period, :payroll_item)
          .where(
            company_id: @company.id,
            time_tracking_source_id: alloc.time_tracking_source_id,
            source_time_entry_id: alloc.source_time_entry_id
          )
          .where.not(id: alloc.id)
          .where(payroll_items: { payroll_reversed_at: nil })
          .where(pay_periods: { parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where.not(pay_periods: { status: "retired_history" })
          .exists?
        return true if other_manual

        TimeTrackingEntryAllocation.joins(:pay_period, :payroll_item)
          .where(
            company_id: @company.id,
            time_tracking_source_id: alloc.time_tracking_source_id,
            source_time_entry_id: alloc.source_time_entry_id
          )
          .where(payroll_items: { payroll_reversed_at: nil })
          .where(pay_periods: { parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where.not(pay_periods: { status: "retired_history" })
          .exists?
      end

      # Gate (b): Spanning-workweek regular/OT reconciliation across native_effective_on.
      def check_spanning_workweek_reconciliation(boundary_report)
        allowed_carryover_by_item = boundary_report.fetch("_allowed_carryover_by_item")
        workweek_config = CompanyWorkweek.for_date(@company.id, @native_effective_on)
        starts_on_weekday = workweek_config&.starts_on_weekday || DEFAULT_WORKWEEK_START_WEEKDAY
        thresholds = CompanyWorkweek.overtime_thresholds_for(workweek_config)
        weekly_threshold = thresholds[:weekly_overtime_threshold_hours]
        daily_threshold = thresholds[:daily_overtime_threshold_hours]

        spanning_ww_start = workweek_start_for(@native_effective_on, starts_on_weekday)
        spanning_ww_end = spanning_ww_start + 6.days
        prior_week_end = @native_effective_on - 1.day
        mid_workweek_cutover = @native_effective_on != spanning_ww_start
        spans_workweek = mid_workweek_cutover &&
          @pay_period.start_date <= spanning_ww_end &&
          @pay_period.end_date >= @native_effective_on

        prior_evidence = if spans_workweek
          resolve_spanning_workweek_evidence(
            spanning_ww_start: spanning_ww_start,
            prior_week_end: prior_week_end,
            daily_threshold: daily_threshold
          )
        else
          { source: "not_required", authoritative: true, employees: {}, batch_ids: [] }
        end

        hourly_items = @active_items.select(&:hourly?)

        if spans_workweek && !prior_evidence[:authoritative]
          add_blocker(
            check: "spanning_workweek",
            code: "missing_spanning_workweek_evidence",
            details: {
              "native_effective_on" => @native_effective_on.iso8601,
              "spanning_workweek_start" => spanning_ww_start.iso8601,
              "spanning_workweek_end" => spanning_ww_end.iso8601,
              "required_prior_week_start" => spanning_ww_start.iso8601,
              "required_prior_week_end" => prior_week_end.iso8601,
              "reason" => prior_evidence[:reason] || "absent"
            }
          )
        end

        employee_rows = []
        total_reg_variance = ZERO
        total_ot_variance = ZERO

        hourly_items.each do |item|
          row_result = reconcile_hourly_item_hours(
            item: item,
            starts_on_weekday: starts_on_weekday,
            weekly_threshold: weekly_threshold,
            daily_threshold: daily_threshold,
            spans_workweek: spans_workweek,
            spanning_ww_start: spanning_ww_start,
            spanning_ww_end: spanning_ww_end,
            prior_evidence: prior_evidence,
            carryover: allowed_carryover_by_item.fetch(item.id, { regular_hours: ZERO, overtime_hours: ZERO })
          )
          employee_rows << row_result
          total_reg_variance += BigDecimal(row_result.fetch("regular_hours_variance")).abs
          total_ot_variance += BigDecimal(row_result.fetch("overtime_hours_variance")).abs
        end

        {
          "passed" => @blockers.none? { |b| b["check"] == "spanning_workweek" },
          "workweek_starts_on_weekday" => starts_on_weekday,
          "workweek_source" => workweek_config ? "company_workweek" : "default_sunday_40h",
          "weekly_overtime_threshold_hours" => fmt_dec(weekly_threshold),
          "daily_overtime_threshold_hours" => daily_threshold ? fmt_dec(daily_threshold) : nil,
          "spans_workweek" => spans_workweek,
          "spanning_workweek_start" => spanning_ww_start.iso8601,
          "spanning_workweek_end" => spanning_ww_end.iso8601,
          "prior_week_legacy_start" => spans_workweek ? spanning_ww_start.iso8601 : nil,
          "prior_week_legacy_end" => spans_workweek ? prior_week_end.iso8601 : nil,
          "evidence_source" => prior_evidence[:source],
          "evidence_authoritative" => prior_evidence[:authoritative],
          "evidence_batch_ids" => prior_evidence[:batch_ids],
          "reconciled_employee_count" => employee_rows.size,
          "total_abs_regular_hours_variance" => fmt_dec(total_reg_variance),
          "total_abs_overtime_hours_variance" => fmt_dec(total_ot_variance),
          "employees" => employee_rows
        }
      end

      def workweek_start_for(date, starts_on_weekday)
        date - ((date.wday - starts_on_weekday) % 7).days
      end

      def resolve_spanning_workweek_evidence(spanning_ww_start:, prior_week_end:, daily_threshold:)
        if !@spanning_workweek_evidence_input.nil?
          return parse_explicit_spanning_workweek_evidence(
            @spanning_workweek_evidence_input,
            spanning_ww_start: spanning_ww_start,
            prior_week_end: prior_week_end,
            daily_threshold: daily_threshold
          )
        end

        load_db_spanning_workweek_evidence(
          spanning_ww_start: spanning_ww_start,
          prior_week_end: prior_week_end
        )
      end

      # Strict affirmative authorization: requires a Hash with exact boolean
      # `authoritative == true`. Missing, string `"false"`, or non-boolean values
      # fail closed.
      def parse_explicit_spanning_workweek_evidence(input, spanning_ww_start:, prior_week_end:, daily_threshold:)
        unless input.is_a?(Hash)
          add_blocker(
            check: "spanning_workweek",
            code: "invalid_spanning_workweek_evidence",
            details: { "reason" => "evidence_must_be_object_with_authoritative_flag" }
          )
          return { source: "explicit", authoritative: false, reason: "invalid_shape", employees: {}, batch_ids: [] }
        end

        raw = input.deep_stringify_keys
        unless raw["authoritative"] == true
          return {
            source: "explicit_unverified",
            authoritative: false,
            reason: "authoritative_true_required",
            employees: {},
            batch_ids: []
          }
        end

        entries = extract_spanning_employee_entries(raw)
        if entries.nil?
          add_blocker(
            check: "spanning_workweek",
            code: "invalid_spanning_workweek_evidence",
            details: { "reason" => "unsupported_evidence_shape" }
          )
          return { source: "explicit", authoritative: false, reason: "invalid_shape", employees: {}, batch_ids: [] }
        end

        employees_map = {}
        entries.each do |employee_id, payload|
          emp_id = parse_int!(employee_id)
          parsed = parse_spanning_employee_entry(
            employee_id: emp_id,
            payload: payload,
            spanning_ww_start: spanning_ww_start,
            prior_week_end: prior_week_end,
            daily_threshold: daily_threshold
          )
          employees_map[emp_id] = parsed if parsed
        rescue ArgumentError, TypeError
          add_blocker(
            check: "spanning_workweek",
            code: "invalid_spanning_workweek_evidence",
            details: { "reason" => "invalid_employee_id" }
          )
        end

        {
          source: "explicit",
          authoritative: true,
          employees: employees_map,
          batch_ids: []
        }
      end

      def extract_spanning_employee_entries(raw)
        return nil unless raw.is_a?(Hash)

        if raw.key?("employees")
          sub = raw["employees"]
          if sub.is_a?(Array)
            return sub.map do |entry|
              return nil unless entry.is_a?(Hash)

              h = entry.deep_stringify_keys
              return nil if h["employee_id"].nil?

              [ h["employee_id"], h ]
            end
          end
          return sub.to_a if sub.is_a?(Hash)

          nil
        else
          meta_keys = %w[authoritative source_batch_id evidence_sha256 workweek_started_on]
          raw.reject { |k, _| meta_keys.include?(k) }.to_a
        end
      end

      def parse_spanning_employee_entry(employee_id:, payload:, spanning_ww_start:, prior_week_end:, daily_threshold:)
        _unused = daily_threshold
        unless payload.is_a?(Hash)
          add_blocker(
            check: "spanning_workweek",
            code: "invalid_spanning_workweek_evidence",
            employee_id: employee_id,
            details: { "reason" => "employee_entry_must_be_object" }
          )
          return nil
        end

        data = payload.deep_stringify_keys

        # Strictly require `days` to be a present Array; no aggregate fallback.
        unless data.key?("days") && data["days"].is_a?(Array)
          add_blocker(
            check: "spanning_workweek",
            code: "invalid_spanning_workweek_evidence",
            employee_id: employee_id,
            details: { "reason" => "days_array_required" }
          )
          return nil
        end

        day_hours = Hash.new(ZERO)
        data["days"].each do |day_entry|
          unless day_entry.is_a?(Hash)
            add_blocker(
              check: "spanning_workweek",
              code: "invalid_spanning_workweek_evidence",
              employee_id: employee_id,
              details: { "reason" => "day_entry_must_be_object" }
            )
            return nil
          end

          day_h = day_entry.deep_stringify_keys
          work_date = parse_date!(day_h["work_date"] || day_h["date"], "spanning_workweek.work_date")
          unless work_date.between?(spanning_ww_start, prior_week_end)
            add_blocker(
              check: "spanning_workweek",
              code: "invalid_spanning_workweek_evidence",
              employee_id: employee_id,
              details: {
                "work_date" => work_date.iso8601,
                "allowed_start" => spanning_ww_start.iso8601,
                "allowed_end" => prior_week_end.iso8601,
                "reason" => "work_date_outside_prior_legacy_span"
              }
            )
            return nil
          end

          hours = if day_h.key?("hours") || day_h.key?("worked_hours")
            raw_val = day_h.key?("hours") ? day_h["hours"] : day_h["worked_hours"]
            parse_strict_decimal(raw_val)
          elsif day_h.key?("regular_hours") || day_h.key?("overtime_hours")
            reg = day_h.key?("regular_hours") ? parse_strict_decimal(day_h["regular_hours"]) : ZERO
            ot = day_h.key?("overtime_hours") ? parse_strict_decimal(day_h["overtime_hours"]) : ZERO
            (reg && ot) ? (reg + ot) : nil
          end

          if hours.nil? || hours.negative? || hours > BigDecimal("24")
            add_blocker(
              check: "spanning_workweek",
              code: "invalid_spanning_workweek_evidence",
              employee_id: employee_id,
              details: { "work_date" => work_date.iso8601, "reason" => "invalid_daily_hours" }
            )
            return nil
          end

          day_hours[work_date] += hours
        end

        { mode: :days, days: day_hours, total_hours: day_hours.values.sum(ZERO).round(2) }
      rescue ArgumentError
        add_blocker(
          check: "spanning_workweek",
          code: "invalid_spanning_workweek_evidence",
          employee_id: employee_id,
          details: { "reason" => "invalid_work_date" }
        )
        nil
      end

      # Authoritative DB discovery: requires a committed REGULAR non-supplemental
      # finalized legacy batch covering spanning_ww_start..prior_week_end. Never
      # silently assumes absent employees worked 0 hours.
      def load_db_spanning_workweek_evidence(spanning_ww_start:, prior_week_end:)
        finalized_imports = TimeTrackingImport.joins(:pay_period)
          .where(company_id: @company.id, status: "applied")
          .where.not(external_batch_id: nil)
          .where.not(external_batch_checksum: nil)
          .where.not(contract_version: nil)
          .where.not(source_cutoff_at: nil)
          .where("COALESCE(time_tracking_imports.raw_payload->>'purpose', '') <> 'supplemental'")
          .where(pay_periods: { status: "committed", cycle: "regular", run_purpose: "regular", parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where("time_tracking_imports.fetch_start_date <= ? AND time_tracking_imports.fetch_end_date >= ?",
            spanning_ww_start, prior_week_end)
          .order(:id).to_a

        if finalized_imports.empty?
          return {
            source: "none",
            authoritative: false,
            reason: "no_finalized_regular_legacy_batch_covering_span",
            employees: {},
            batch_ids: []
          }
        end

        allocations = TimeTrackingEntryAllocation.joins(:pay_period, :payroll_item)
          .where(
            company_id: @company.id,
            time_tracking_import_id: finalized_imports.map(&:id),
            original_work_date: spanning_ww_start..prior_week_end
          )
          .where(payroll_items: { payroll_reversed_at: nil })
          .where(pay_periods: { status: "committed", cycle: "regular", run_purpose: "regular", parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .order(:employee_id, :original_work_date, :id)
          .to_a

        by_employee = Hash.new { |h, k| h[k] = Hash.new(ZERO) }
        allocations.each do |alloc|
          by_employee[alloc.employee_id][alloc.original_work_date] += alloc.total_hours.to_d
        end

        employees_map = by_employee.transform_values do |days_hash|
          { mode: :days, days: days_hash, total_hours: days_hash.values.sum(ZERO).round(2) }
        end

        {
          source: "db_finalized_legacy_batch",
          authoritative: true,
          employees: employees_map,
          batch_ids: finalized_imports.map(&:id).sort
        }
      end

      def reconcile_hourly_item_hours(
        item:,
        starts_on_weekday:,
        weekly_threshold:,
        daily_threshold:,
        spans_workweek:,
        spanning_ww_start:,
        spanning_ww_end:,
        prior_evidence:,
        carryover:
      )
        native_allocs = item.payroll_time_allocations
          .select { |a| a.ledger_key == PayrollTimeAllocation::NATIVE_CLOCK }
          .sort_by { |a| [ a.work_date, a.id ] }

        native_days = Hash.new(ZERO)
        native_allocs.each do |alloc|
          alloc_total = (alloc.regular_hours.to_d + alloc.overtime_hours.to_d).round(2)
          dtr_hours = alloc.daily_time_record&.actual_worked_hours&.to_d&.round(2)
          if dtr_hours && alloc_total != dtr_hours
            add_blocker(
              check: "spanning_workweek",
              code: "hours_reconciliation_mismatch",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "work_date" => alloc.work_date.iso8601,
                "allocated_hours" => fmt_dec(alloc_total),
                "daily_time_record_hours" => fmt_dec(dtr_hours),
                "reason" => "allocation_vs_daily_time_record_mismatch"
              }
            )
          end
          native_days[alloc.work_date] += alloc_total
        end

        first_ww_start = workweek_start_for(@pay_period.start_date, starts_on_weekday)
        if first_ww_start < @pay_period.start_date && first_ww_start >= @native_effective_on
          DailyTimeRecord.current.native_clock
            .where(
              company_id: @company.id,
              employee_id: item.employee_id,
              work_date: first_ww_start..(@pay_period.start_date - 1.day)
            )
            .order(:work_date, :id)
            .each do |dtr|
              native_days[dtr.work_date] += dtr.actual_worked_hours.to_d
            end
        end

        work_profile = EmployeeWorkProfile.for_date(item.employee_id, @pay_period.start_date)
        exempt = work_profile&.confirmed? == true && work_profile.exempt? == true

        has_native_days_in_span = spans_workweek && native_days.keys.any? do |d|
          d >= @native_effective_on && d <= spanning_ww_end && native_days[d].positive?
        end

        prior_entry = nil
        prior_hours_total = ZERO
        employee_missing_span_evidence = false

        if spans_workweek && !exempt && prior_evidence[:authoritative]
          if prior_evidence[:employees].key?(item.employee_id)
            prior_entry = prior_evidence[:employees].fetch(item.employee_id)
            prior_hours_total = prior_entry[:total_hours].to_d
          elsif has_native_days_in_span
            employee_missing_span_evidence = true
            add_blocker(
              check: "spanning_workweek",
              code: "missing_spanning_workweek_evidence",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "spanning_workweek_start" => spanning_ww_start.iso8601,
                "spanning_workweek_end" => spanning_ww_end.iso8601,
                "reason" => "employee_missing_from_spanning_workweek_evidence"
              }
            )
          end
        end

        workweek_starts = native_days.keys.map { |d| workweek_start_for(d, starts_on_weekday) }.uniq.sort
        expected_native_reg = ZERO
        expected_native_ot = ZERO
        spanning_ww_native_reg = ZERO
        spanning_ww_native_ot = ZERO

        workweek_starts.each do |ww_start|
          ww_end = ww_start + 6.days
          cumulative_reg = ZERO

          if spans_workweek && ww_start == spanning_ww_start && prior_entry
            prior_entry[:days].keys.sort.each do |d|
              reg, = allocate_day_hours(
                worked: prior_entry[:days].fetch(d),
                cumulative_reg: cumulative_reg,
                weekly_threshold: weekly_threshold,
                daily_threshold: daily_threshold,
                exempt: exempt
              )
              cumulative_reg += reg
            end
          end

          (ww_start..ww_end).each do |work_date|
            next unless native_days.key?(work_date)

            worked = native_days.fetch(work_date)
            day_reg, day_ot = allocate_day_hours(
              worked: worked,
              cumulative_reg: cumulative_reg,
              weekly_threshold: weekly_threshold,
              daily_threshold: daily_threshold,
              exempt: exempt
            )
            cumulative_reg += day_reg

            next unless work_date.between?(@pay_period.start_date, @pay_period.end_date)

            expected_native_reg += day_reg
            expected_native_ot += day_ot
            if spans_workweek && ww_start == spanning_ww_start
              spanning_ww_native_reg += day_reg
              spanning_ww_native_ot += day_ot
            end
          end
        end

        carryover_reg = carryover[:regular_hours].to_d
        carryover_ot = carryover[:overtime_hours].to_d
        expected_total_reg = (expected_native_reg + carryover_reg).round(2)
        expected_total_ot = (expected_native_ot + carryover_ot).round(2)

        actual_reg = item.hours_worked.to_d.round(2)
        actual_ot = item.overtime_hours.to_d.round(2)
        reg_variance = (actual_reg - expected_total_reg).round(2)
        ot_variance = (actual_ot - expected_total_ot).round(2)

        if (reg_variance != ZERO || ot_variance != ZERO) && !employee_missing_span_evidence &&
            (!spans_workweek || prior_evidence[:authoritative])
          code = has_native_days_in_span ? "spanning_workweek_overtime_mismatch" : "hours_reconciliation_mismatch"
          add_blocker(
            check: "spanning_workweek",
            code: code,
            employee_id: item.employee_id,
            payroll_item_id: item.id,
            details: {
              "expected_regular_hours" => fmt_dec(expected_total_reg),
              "actual_regular_hours" => fmt_dec(actual_reg),
              "regular_hours_variance" => fmt_dec(reg_variance),
              "expected_overtime_hours" => fmt_dec(expected_total_ot),
              "actual_overtime_hours" => fmt_dec(actual_ot),
              "overtime_hours_variance" => fmt_dec(ot_variance),
              "prior_week_legacy_hours" => fmt_dec(prior_hours_total)
            }
          )
        end

        {
          "employee_id" => item.employee_id,
          "payroll_item_id" => item.id,
          "prior_week_legacy_hours" => fmt_dec(prior_hours_total),
          "spanning_workweek_native_regular_hours" => fmt_dec(spanning_ww_native_reg),
          "spanning_workweek_native_overtime_hours" => fmt_dec(spanning_ww_native_ot),
          "expected_native_regular_hours" => fmt_dec(expected_native_reg),
          "expected_native_overtime_hours" => fmt_dec(expected_native_ot),
          "legacy_carryover_regular_hours" => fmt_dec(carryover_reg),
          "legacy_carryover_overtime_hours" => fmt_dec(carryover_ot),
          "expected_total_regular_hours" => fmt_dec(expected_total_reg),
          "expected_total_overtime_hours" => fmt_dec(expected_total_ot),
          "actual_regular_hours" => fmt_dec(actual_reg),
          "actual_overtime_hours" => fmt_dec(actual_ot),
          "regular_hours_variance" => fmt_dec(reg_variance),
          "overtime_hours_variance" => fmt_dec(ot_variance)
        }
      end

      def allocate_day_hours(worked:, cumulative_reg:, weekly_threshold:, daily_threshold:, exempt:)
        worked_d = worked.to_d
        return [ worked_d, ZERO ] if exempt

        if daily_threshold
          daily_reg_candidate = [ worked_d, daily_threshold ].min
          daily_ot = [ worked_d - daily_threshold, ZERO ].max
        else
          daily_reg_candidate = worked_d
          daily_ot = ZERO
        end

        remaining_weekly_reg = [ weekly_threshold - cumulative_reg, ZERO ].max
        day_reg = [ daily_reg_candidate, remaining_weekly_reg ].min
        weekly_ot = [ daily_reg_candidate - day_reg, ZERO ].max
        [ day_reg, daily_ot + weekly_ot ]
      end

      # Gate (c): Independent pure-BigDecimal gross, taxes, non-tax deductions,
      # net pay, and unique 1:1 legacy-adjustment money reconciliation ($0.00 diff).
      def check_money_reconciliation(boundary_report)
        allowed_carryover_by_item = boundary_report.fetch("_allowed_carryover_by_item")
        total_gross = ZERO
        total_taxes = ZERO
        total_non_tax_deductions = ZERO
        total_deductions = ZERO
        total_non_taxable = ZERO
        total_net = ZERO
        total_abs_gross_diff = ZERO
        total_abs_deductions_diff = ZERO
        total_abs_net_diff = ZERO
        item_reports = []

        @active_items.each do |item|
          actual_gross = item.gross_pay.to_d.round(2)
          actual_deductions = item.total_deductions.to_d.round(2)
          actual_net = item.net_pay.to_d.round(2)

          taxes_total = (
            item.withholding_tax.to_d +
            item.additional_withholding.to_d +
            item.social_security_tax.to_d +
            item.medicare_tax.to_d
          ).round(2)

          non_tax_deductions = compute_non_tax_deductions(item)
          expected_deductions = (taxes_total + non_tax_deductions).round(2)

          non_taxable_additions = (
            item.non_taxable_pay.to_d +
            decimal_payroll_adjustments_total(item, "non_taxable_addition") +
            decimal_payroll_field_entries_total(item, "non_taxable_addition")
          ).round(2)

          verify_native_exact_pay(item)
          expected_gross, gross_diff = compute_expected_gross_and_diff(item)
          if gross_diff != ZERO
            add_blocker(
              check: "money_reconciliation",
              code: "gross_pay_reconciliation_mismatch",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "actual_gross_pay" => fmt_dec(actual_gross),
                "expected_gross_pay" => fmt_dec(expected_gross),
                "gross_pay_diff" => fmt_dec(gross_diff)
              }
            )
          end

          # Cross-check non-taxable earnings lines if present.
          if item.payroll_item_earnings.any?
            non_taxable_lines_sum = decimal_earnings_rows_total(item, non_taxable: true)
            if non_taxable_lines_sum != non_taxable_additions
              add_blocker(
                check: "money_reconciliation",
                code: "net_pay_reconciliation_mismatch",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: {
                  "reason" => "non_taxable_earnings_lines_mismatch",
                  "expected_non_taxable_additions" => fmt_dec(non_taxable_additions),
                  "earnings_lines_non_taxable_total" => fmt_dec(non_taxable_lines_sum)
                }
              )
            end
          end

          deductions_diff = (actual_deductions - expected_deductions).round(2)
          if deductions_diff != ZERO
            add_blocker(
              check: "money_reconciliation",
              code: "deductions_reconciliation_mismatch",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "actual_total_deductions" => fmt_dec(actual_deductions),
                "expected_total_deductions" => fmt_dec(expected_deductions),
                "taxes" => fmt_dec(taxes_total),
                "non_tax_deductions" => fmt_dec(non_tax_deductions),
                "deductions_diff" => fmt_dec(deductions_diff)
              }
            )
          end

          # Independent net pay identity: expected_gross - taxes - non_tax_deductions + non_taxable_additions.
          raw_independent_net = (expected_gross - taxes_total - non_tax_deductions + non_taxable_additions).round(2)
          independent_expected_net = !item.correction_entry? && raw_independent_net.negative? ? ZERO : raw_independent_net

          raw_stored_net = (actual_gross - actual_deductions + non_taxable_additions).round(2)
          stored_expected_net = !item.correction_entry? && raw_stored_net.negative? ? ZERO : raw_stored_net

          net_diff = if actual_net != stored_expected_net
            (actual_net - stored_expected_net).round(2)
          else
            (actual_net - independent_expected_net).round(2)
          end

          if net_diff != ZERO
            add_blocker(
              check: "money_reconciliation",
              code: "net_pay_reconciliation_mismatch",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "actual_net_pay" => fmt_dec(actual_net),
                "expected_net_pay" => fmt_dec(independent_expected_net),
                "net_pay_diff" => fmt_dec(net_diff)
              }
            )
          end

          total_gross += actual_gross
          total_taxes += taxes_total
          total_non_tax_deductions += non_tax_deductions
          total_deductions += actual_deductions
          total_non_taxable += non_taxable_additions
          total_net += actual_net
          total_abs_gross_diff += gross_diff.abs
          total_abs_deductions_diff += deductions_diff.abs
          total_abs_net_diff += net_diff.abs

          item_reports << {
            "employee_id" => item.employee_id,
            "payroll_item_id" => item.id,
            "gross_pay" => fmt_dec(actual_gross),
            "taxes" => fmt_dec(taxes_total),
            "non_tax_deductions" => fmt_dec(non_tax_deductions),
            "deductions" => fmt_dec(actual_deductions),
            "non_taxable_additions" => fmt_dec(non_taxable_additions),
            "net_pay" => fmt_dec(actual_net),
            "gross_diff" => fmt_dec(gross_diff),
            "deductions_diff" => fmt_dec(deductions_diff),
            "net_diff" => fmt_dec(net_diff)
          }
        end

        legacy_recon = reconcile_legacy_adjustments(allowed_carryover_by_item)

        {
          "passed" => @blockers.none? { |b| b["check"] == "money_reconciliation" },
          "totals" => {
            "gross_pay" => fmt_dec(total_gross),
            "taxes" => fmt_dec(total_taxes),
            "non_tax_deductions" => fmt_dec(total_non_tax_deductions),
            "deductions" => fmt_dec(total_deductions),
            "non_taxable_additions" => fmt_dec(total_non_taxable),
            "net_pay" => fmt_dec(total_net),
            "legacy_adjustments_expected" => legacy_recon.fetch("expected_total"),
            "legacy_adjustments_applied" => legacy_recon.fetch("applied_total"),
            "legacy_carryover_hours_dollars" => legacy_recon.fetch("carryover_hours_dollars"),
            "unexplained_gross_diff" => fmt_dec(total_abs_gross_diff),
            "unexplained_deductions_diff" => fmt_dec(total_abs_deductions_diff),
            "unexplained_net_diff" => fmt_dec(total_abs_net_diff),
            "unexplained_legacy_adjustment_diff" => legacy_recon.fetch("unexplained_diff")
          },
          "legacy_adjustments" => legacy_recon,
          "items" => item_reports
        }
      end

      def decimal_custom_earnings_total(item)
        Array(item.custom_earnings).sum(ZERO) { |ce| line_amount(ce["amount"]) }.round(2)
      end

      def decimal_custom_deductions_total(item)
        Array(item.custom_deductions).sum(ZERO) { |cd| line_amount(cd["amount"]) }.round(2)
      end

      def decimal_payroll_adjustments_total(item, treatment)
        item.active_payroll_adjustments
          .select { |row| row["treatment"] == treatment }
          .sum(ZERO) { |row| line_amount(row["amount"]) }
          .round(2)
      end

      def decimal_payroll_field_entries_total(item, treatment)
        item.payroll_field_entries_for_calculation
          .select { |entry| entry.active? && entry.tax_treatment == treatment }
          .sum(ZERO) { |entry| entry.amount.to_d }
          .round(2)
      end

      def decimal_earnings_rows_total(item, non_taxable:)
        non_taxable_cats = defined?(PayrollEarningsRounding) ? PayrollEarningsRounding::NON_TAXABLE_CATEGORIES : %w[non_taxable reimbursement]
        rows = item.payroll_item_earnings.select do |row|
          is_non_taxable = row.category.in?(non_taxable_cats)
          non_taxable ? is_non_taxable : !is_non_taxable
        end
        rows.sum(ZERO) { |row| row.amount.to_d }.round(2)
      end

      def compute_expected_gross_and_diff(item)
        actual_gross = item.gross_pay.to_d.round(2)
        expected_gross = actual_gross
        diffs = []

        if item.hourly?
          exact = native_exact_buckets(item)
          wage_pay = if item.wage_rate_hours.present?
            item.wage_rate_hours.each_with_index.sum(ZERO) do |entry, index|
              rate = parse_stored_decimal(entry["rate"])
              # Payroll time's exact cents (29 CFR 778.115 weighted overtime),
              # where the calculator trusts them; hours x rate otherwise.
              worked = if exact[index]
                parse_stored_decimal(entry["regular_pay"]) + parse_stored_decimal(entry["overtime_pay"])
              else
                line_amount(parse_stored_decimal(entry["regular_hours"]) * rate) +
                  line_amount(parse_stored_decimal(entry["overtime_hours"]) * rate * OVERTIME_MULTIPLIER)
              end
              worked +
                line_amount(parse_stored_decimal(entry["holiday_hours"]) * rate) +
                line_amount(parse_stored_decimal(entry["pto_hours"]) * rate)
            end
          else
            rate = item.pay_rate.to_d
            line_amount(item.hours_worked.to_d * rate) +
              line_amount(item.overtime_hours.to_d * rate * OVERTIME_MULTIPLIER) +
              line_amount(item.holiday_hours.to_d * rate) +
              line_amount(item.pto_hours.to_d * rate)
          end

          expected_gross = (
            wage_pay +
            item.reported_tips.to_d +
            item.bonus.to_d +
            item.service_charge_wages.to_d +
            decimal_custom_earnings_total(item) +
            decimal_payroll_adjustments_total(item, "taxable_addition") +
            decimal_payroll_field_entries_total(item, "taxable_addition")
          ).round(2)
          diffs << (actual_gross - expected_gross).round(2)
        end

        if item.payroll_item_earnings.any?
          taxable_earnings_sum = decimal_earnings_rows_total(item, non_taxable: false)
          expected_gross = taxable_earnings_sum unless item.hourly?
          diffs << (actual_gross - taxable_earnings_sum).round(2)
        end

        diff = diffs.find { |d| d != ZERO } || ZERO
        [ expected_gross, diff ]
      end

      # Which buckets carry trusted Payroll time cents, by the calculator's own
      # rule; none when it refuses them (verify_native_exact_pay reports that).
      def native_exact_buckets(item)
        Timekeeping::NativeExactPay.honored(item)
      rescue ArgumentError
        item.wage_rate_hours.map { false }
      end

      # A Payroll time paycheck's rate buckets, cents included, must be the
      # ones its application recorded, and the calculator must trust them.
      # Provenance is resolved even with no buckets, so a paycheck whose
      # Payroll time buckets were removed is reported, not checked as scalar pay.
      def verify_native_exact_pay(item)
        begin
          Timekeeping::NativeExactPay.honored(item)
        rescue ArgumentError => error
          add_blocker(check: "money_reconciliation", code: "native_exact_pay_invalid", employee_id: item.employee_id,
            payroll_item_id: item.id, details: { "reason" => error.message })
          return
        end
        return unless item.hours_source_key == Timekeeping::NativePayApply::SOURCE_KEY

        application = NativeTimePayApplication.where(pay_period_id: item.pay_period_id).order(:id).last
        line = application&.lines&.find { |row| row["employee_id"] == item.employee_id && row["outcome"].in?(%w[applied unchanged]) }
        # Single-rate Payroll time has no rate buckets on either side.
        return if item.wage_rate_hours.empty? && Array(line&.dig("wage_rate_hours")).empty?
        return if line && Timekeeping::NativePayApply.saved_buckets(item.wage_rate_hours) ==
          Timekeeping::NativePayApply.saved_buckets(line["wage_rate_hours"])

        add_blocker(check: "money_reconciliation", code: "native_exact_pay_mismatch", employee_id: item.employee_id,
          payroll_item_id: item.id, details: { "application_id" => application&.id })
      end

      def compute_non_tax_deductions(item)
        itemized = item.payroll_item_deductions.to_a
        itemized_pre_tax = itemized.select(&:pre_tax?).sum(ZERO) { |d| d.amount.to_d }
        itemized_post_tax = itemized.select(&:post_tax?).sum(ZERO) { |d| d.amount.to_d }
        direct_loan = item.loan_deduction.to_d.positive? ? item.loan_deduction.to_d : ZERO

        post_tax_deductions = if itemized.any?
          itemized_post_tax + direct_loan
        else
          item.loan_payment.to_d + item.insurance_payment.to_d
        end

        (
          item.retirement_payment.to_d +
          item.roth_retirement_payment.to_d +
          itemized_pre_tax +
          decimal_payroll_adjustments_total(item, "pre_tax_deduction") +
          post_tax_deductions +
          decimal_custom_deductions_total(item) +
          decimal_payroll_adjustments_total(item, "post_tax_deduction") +
          item.tips_paid_out.to_d
        ).round(2)
      end

      def reconcile_legacy_adjustments(allowed_carryover_by_item)
        carryover_dollars = @active_items.sum(ZERO) do |item|
          carryover = allowed_carryover_by_item.fetch(item.id, { regular_hours: ZERO, overtime_hours: ZERO })
          carryover_hours_dollars(item, carryover)
        end

        # Never fabricate expected == applied when no legacy_adjustments input was supplied.
        if @legacy_adjustments_input.nil?
          return {
            "provided" => false,
            "count" => 0,
            "carryover_hours_dollars" => fmt_dec(carryover_dollars),
            "expected_total" => fmt_dec(ZERO),
            "applied_total" => fmt_dec(ZERO),
            "unexplained_diff" => fmt_dec(ZERO),
            "entries" => []
          }
        end

        unless @legacy_adjustments_input.is_a?(Array)
          add_blocker(
            check: "money_reconciliation",
            code: "legacy_adjustment_money_mismatch",
            details: { "reason" => "legacy_adjustments_must_be_array" }
          )
          return {
            "provided" => true,
            "count" => 0,
            "carryover_hours_dollars" => fmt_dec(carryover_dollars),
            "expected_total" => fmt_dec(ZERO),
            "applied_total" => fmt_dec(ZERO),
            "unexplained_diff" => fmt_dec(ZERO),
            "entries" => []
          }
        end

        items_by_employee = @active_items.index_by(&:employee_id)
        adjustment_pools = @active_items.to_h do |item|
          [ item.id, build_consumable_adjustment_pool(item, allowed_carryover_by_item) ]
        end

        seen_references = Set.new
        expected_total = ZERO
        applied_total = ZERO
        abs_diff_total = ZERO
        results = []

        @legacy_adjustments_input.each_with_index do |raw_entry, index|
          unless raw_entry.is_a?(Hash)
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_money_mismatch",
              details: { "entry_index" => index, "reason" => "entry_must_be_object" }
            )
            next
          end

          entry = raw_entry.deep_stringify_keys
          emp_id = parse_int!(entry["employee_id"])
          raw_amount = entry["amount"]
          amount = parse_strict_decimal(raw_amount)
          orig_date = entry["original_work_date"].present? ? parse_date!(entry["original_work_date"], "legacy_adjustments.original_work_date") : nil
          ref_id = entry["reference_id"].to_s.strip.presence
          raw_kind = entry["kind"].nil? ? "any" : entry["kind"].to_s.strip

          unless ALLOWED_ADJUSTMENT_KINDS.include?(raw_kind)
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_invalid_kind",
              employee_id: emp_id,
              details: { "entry_index" => index, "reason" => "kind_not_allowlisted" }
            )
            next
          end

          if amount.nil?
            reason = raw_amount.is_a?(Float) ? "float_not_permitted" : "invalid_amount"
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_money_mismatch",
              employee_id: emp_id,
              details: { "entry_index" => index, "reason" => reason }
            )
            next
          end

          if amount != amount.round(2)
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_money_mismatch",
              employee_id: emp_id,
              details: { "entry_index" => index, "reason" => "sub_cent_precision_not_permitted" }
            )
            next
          end

          if amount.zero?
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_money_mismatch",
              employee_id: emp_id,
              details: { "entry_index" => index, "reason" => "zero_amount_adjustment_without_slot" }
            )
            next
          end

          if orig_date.nil? || orig_date >= @native_effective_on
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_on_or_after_boundary",
              employee_id: emp_id,
              details: {
                "entry_index" => index,
                "original_work_date" => orig_date&.iso8601,
                "native_effective_on" => @native_effective_on.iso8601
              }
            )
            next
          end

          if ref_id && !seen_references.add?(ref_id)
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_duplicate_paying_path",
              employee_id: emp_id,
              details: {
                "entry_index" => index,
                "reference_sha256" => Digest::SHA256.hexdigest(ref_id)
              }
            )
            next
          end

          item = items_by_employee[emp_id]
          expected_amt = amount
          applied = if item
            consume_legacy_adjustment_from_pool!(
              pool: adjustment_pools.fetch(item.id),
              expected_amount: expected_amt,
              kind: raw_kind,
              label: entry["label"].to_s.strip.presence
            )
          else
            ZERO
          end
          diff = (applied - expected_amt).round(2)

          expected_total += expected_amt
          applied_total += applied
          abs_diff_total += diff.abs

          if diff != ZERO
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_money_mismatch",
              employee_id: emp_id,
              payroll_item_id: item&.id,
              details: {
                "entry_index" => index,
                "kind" => raw_kind,
                "expected_amount" => fmt_dec(expected_amt),
                "applied_amount" => fmt_dec(applied),
                "diff" => fmt_dec(diff)
              }
            )
          end

          results << {
            "employee_id" => emp_id,
            "payroll_item_id" => item&.id,
            "original_work_date" => orig_date.iso8601,
            "kind" => raw_kind,
            "reference_sha256" => ref_id ? Digest::SHA256.hexdigest(ref_id) : nil,
            "expected_amount" => fmt_dec(expected_amt),
            "applied_amount" => fmt_dec(applied),
            "diff" => fmt_dec(diff)
          }
        rescue ArgumentError, TypeError
          add_blocker(
            check: "money_reconciliation",
            code: "legacy_adjustment_money_mismatch",
            details: { "entry_index" => index, "reason" => "invalid_entry_format" }
          )
        end

        {
          "provided" => true,
          "count" => @legacy_adjustments_input.size,
          "carryover_hours_dollars" => fmt_dec(carryover_dollars),
          "expected_total" => fmt_dec(expected_total),
          "applied_total" => fmt_dec(applied_total),
          "unexplained_diff" => fmt_dec(abs_diff_total),
          "entries" => results
        }
      end

      def carryover_hours_dollars(item, carryover)
        rate = item.pay_rate.to_d
        (
          line_amount(carryover[:regular_hours].to_d * rate) +
          line_amount(carryover[:overtime_hours].to_d * rate * OVERTIME_MULTIPLIER)
        ).round(2)
      end

      # Builds a strict 1:1 consumable list of adjustment slots on a PayrollItem:
      # each slot can be matched by at most ONE adjustment claim of exact equal amount
      # (never split across multiple references or combined across slots).
      def build_consumable_adjustment_pool(item, allowed_carryover_by_item)
        slots = []
        carryover = allowed_carryover_by_item.fetch(item.id, { regular_hours: ZERO, overtime_hours: ZERO })
        carryover_pay = carryover_hours_dollars(item, carryover)
        if carryover_pay.nonzero?
          slots << { kind: "carryover_hours", label: nil, amount: carryover_pay, consumed: false }
        end

        item.active_payroll_adjustments.each do |row|
          amt = line_amount(row["amount"])
          next if amt.zero?

          slots << {
            kind: row["treatment"].to_s,
            label: row["label"].to_s.strip.presence,
            amount: amt,
            consumed: false
          }
        end

        item.payroll_field_entries_for_calculation.each do |entry|
          next unless entry.active?

          amt = entry.amount.to_d.round(2)
          next if amt.zero?

          slots << {
            kind: entry.tax_treatment.to_s,
            label: entry.label.to_s.strip.presence,
            amount: amt,
            consumed: false
          }
        end

        Array(item.custom_earnings).each do |row|
          amt = line_amount(row["amount"])
          next if amt.zero?

          slots << { kind: "taxable_addition", label: row["label"].to_s.strip.presence, amount: amt, consumed: false }
        end

        Array(item.custom_deductions).each do |row|
          amt = line_amount(row["amount"])
          next if amt.zero?

          slots << { kind: "post_tax_deduction", label: row["label"].to_s.strip.presence, amount: amt, consumed: false }
        end

        if item.bonus.to_d.nonzero?
          slots << { kind: "taxable_addition", label: nil, amount: item.bonus.to_d.round(2), consumed: false }
        end

        if item.non_taxable_pay.to_d.nonzero?
          slots << { kind: "non_taxable_addition", label: nil, amount: item.non_taxable_pay.to_d.round(2), consumed: false }
        end

        slots
      end

      # Strict 1:1 exact-amount slot matching: never rounds, splits, combines,
      # or accepts a zero-dollar claim without a matching slot.
      def consume_legacy_adjustment_from_pool!(pool:, expected_amount:, kind:, label:)
        exact = pool.find do |slot|
          next false if slot[:consumed]
          next false unless slot[:amount] == expected_amount
          next false unless kind == "any" || slot[:kind] == kind
          next false if label.present? && slot[:label] != label

          true
        end
        return ZERO unless exact

        exact[:consumed] = true
        expected_amount
      end

      # Gate (d): Fresh approval on final payable revision & stale-commit/release hold.
      def check_approval_freshness
        unless @pay_period.approved? || @pay_period.committed?
          add_blocker(
            check: "approval_freshness",
            code: "pay_period_not_approved",
            details: { "status" => @pay_period.status }
          )
          return {
            "passed" => false,
            "state" => "not_approved",
            "pay_period_status" => @pay_period.status,
            "client_approval_required" => @pay_period.client_payroll_approval_required?,
            "approval_seal_id" => nil,
            "commit_seal_id" => nil,
            "payable_revision_fresh" => false,
            "source_fresh" => false,
            "covered_by_late_correction_disposition" => false,
            "disposition_ids" => []
          }
        end

        freshness = PayrollSourceFreshness.new(@pay_period)
        current_evidence = freshness.evidence(lock: false)
        client_required = @pay_period.client_payroll_approval_required?

        # Strict binding: NEVER fall back to an older staff seal when current approved_at has none.
        staff_seal = if @pay_period.approved_at.present?
          PayrollSourceSeal.where(
            company_id: @company.id,
            pay_period_id: @pay_period.id,
            stage: "staff_approval",
            sealed_at: @pay_period.approved_at
          ).order(id: :desc).first
        end

        current_package = @pay_period.payroll_review_packages.current.order(revision: :desc).first
        client_seal = if client_required && current_package&.approved?
          PayrollSourceSeal.where(
            company_id: @company.id,
            pay_period_id: @pay_period.id,
            stage: "client_approval",
            payroll_review_package_id: current_package.id
          ).order(id: :desc).first
        end

        # Strict binding: NEVER fall back to an older commit seal when committed_at has none.
        commit_seal = if @pay_period.committed? && @pay_period.committed_at.present?
          PayrollSourceSeal.where(
            company_id: @company.id,
            pay_period_id: @pay_period.id,
            stage: "commit",
            sealed_at: @pay_period.committed_at
          ).order(id: :desc).first
        end

        if client_required && (!current_package&.approved? || current_package.changes_requested_at.present?)
          add_blocker(
            check: "approval_freshness",
            code: "client_approval_incomplete",
            details: {
              "review_package_id" => current_package&.id,
              "review_package_status" => current_package&.status
            }
          )
        end

        if staff_seal.nil?
          add_blocker(
            check: "approval_freshness",
            code: "missing_approval_seal",
            details: { "expected_stage" => "staff_approval" }
          )
        end

        if client_required && client_seal.nil?
          add_blocker(
            check: "approval_freshness",
            code: "missing_approval_seal",
            details: { "expected_stage" => "client_approval" }
          )
        end

        approval_seal = client_required ? client_seal : staff_seal

        if @pay_period.committed? && commit_seal.nil?
          add_blocker(
            check: "approval_freshness",
            code: "missing_commit_seal",
            details: { "pay_period_status" => @pay_period.status }
          )
        end

        reference_seal = @pay_period.committed? ? (commit_seal || approval_seal) : approval_seal

        # The first native run counts converted history on its leading
        # workweek days, because they decide overtime (design 2.5 item 5).
        # Every version 4 seal must have been made with the exclusion off.
        [ staff_seal, client_seal, commit_seal ].compact.uniq.each do |seal|
          next unless seal.evidence.to_h["version"].to_i >= 4 && PayrollSourceFreshness.stored_exclusion(seal) != false

          add_blocker(
            check: "approval_freshness",
            code: "converted_history_excluded",
            details: { "seal_id" => seal.id, "seal_stage" => seal.stage }
          )
        end

        if @pay_period.calculated_at.present? && @pay_period.approved_at.present? &&
            @pay_period.calculated_at > @pay_period.approved_at
          add_blocker(
            check: "approval_freshness",
            code: "stale_approval_after_correction",
            details: { "reason" => "recalculated_after_approval" }
          )
        end

        latest_app = NativeTimePayApplication.where(company_id: @company.id, pay_period_id: @pay_period.id).order(:id).last
        if latest_app && approval_seal && latest_app.applied_at > approval_seal.sealed_at
          add_blocker(
            check: "approval_freshness",
            code: "stale_approval_after_correction",
            details: {
              "reason" => "native_time_reapplied_after_approval",
              "native_time_pay_application_id" => latest_app.id,
              "approval_seal_id" => approval_seal.id
            }
          )
        end

        payable_revision_fresh = true
        if approval_seal && approval_seal.payable_revision_digest != current_evidence.payable_revision_digest
          payable_revision_fresh = false
          add_blocker(
            check: "approval_freshness",
            code: "stale_approval_after_correction",
            details: {
              "reason" => "payable_revision_changed_after_approval",
              "approval_seal_id" => approval_seal.id,
              "sealed_payable_revision_digest" => approval_seal.payable_revision_digest,
              "current_payable_revision_digest" => current_evidence.payable_revision_digest
            }
          )
        end

        if @pay_period.committed? && commit_seal && approval_seal &&
            commit_seal.payable_revision_digest != approval_seal.payable_revision_digest
          payable_revision_fresh = false
          add_blocker(
            check: "approval_freshness",
            code: "stale_approval_after_correction",
            details: {
              "reason" => "committed_revision_differs_from_approval",
              "approval_seal_id" => approval_seal.id,
              "commit_seal_id" => commit_seal.id
            }
          )
        end

        if @pay_period.committed? && commit_seal &&
            commit_seal.payable_revision_digest != current_evidence.payable_revision_digest
          payable_revision_fresh = false
          add_blocker(
            check: "approval_freshness",
            code: "stale_approval_after_correction",
            details: {
              "reason" => "payable_revision_changed_after_commit",
              "commit_seal_id" => commit_seal.id
            }
          )
        end

        source_fresh = false
        covered_by_disposition = false
        verified_dispositions = []

        # Compared as the approval seal's evidence version saw it (#1324).
        approval_version = approval_seal&.evidence.to_h["version"].to_i
        commit_digest = commit_seal && approval_seal && PayrollSourceFreshness.source_digest_as_of(commit_seal, approval_version)
        if @pay_period.committed? && approval_seal && commit_seal &&
            approval_seal.source_digest != commit_digest
          pre_commit_chain = verify_late_correction_chain(
            seal: approval_seal,
            current_source_digest: commit_digest
          )
          verified_dispositions.concat(pre_commit_chain[:dispositions])
          if pre_commit_chain[:covered] && pre_commit_chain[:valid]
            covered_by_disposition = true
          elsif !pre_commit_chain[:covered]
            add_blocker(
              check: "approval_freshness",
              code: "stale_approval_after_correction",
              details: {
                "reason" => "source_changed_between_approval_and_commit_without_covering_disposition",
                "approval_seal_id" => approval_seal.id,
                "commit_seal_id" => commit_seal.id
              }
            )
          end
        end

        if reference_seal
          # Compared with the seal's stored exclude_converted_history.
          current_evidence = current_evidence.as_of(reference_seal.evidence.to_h["version"].to_i,
            exclude_converted_history: PayrollSourceFreshness.stored_exclusion(reference_seal))
          if reference_seal.source_digest == current_evidence.source_digest
            source_fresh = !covered_by_disposition
          else
            chain_result = verify_late_correction_chain(
              seal: reference_seal,
              current_source_digest: current_evidence.source_digest
            )
            verified_dispositions.concat(chain_result[:dispositions])

            if chain_result[:covered] && chain_result[:valid]
              covered_by_disposition = true
            elsif !chain_result[:covered]
              add_blocker(
                check: "approval_freshness",
                code: "stale_approval_after_correction",
                details: {
                  "reason" => "source_changed_after_seal_without_covering_disposition",
                  "seal_id" => reference_seal.id,
                  "seal_stage" => reference_seal.stage,
                  "sealed_source_digest" => reference_seal.source_digest,
                  "current_source_digest" => current_evidence.source_digest
                }
              )
            end
          end
        end

        verified_dispositions = verified_dispositions.uniq(&:id)

        superseded_dtr_ids = PayrollTimeAllocation.native_clock.joins(:daily_time_record)
          .where(payroll_item_id: @active_items.map(&:id))
          .where.not(daily_time_records: { superseded_at: nil })
          .pluck(:daily_time_record_id)
          .uniq.sort

        if superseded_dtr_ids.any? && !covered_by_disposition
          add_blocker(
            check: "approval_freshness",
            code: "stale_approval_after_correction",
            details: {
              "reason" => "allocated_daily_time_records_superseded",
              "superseded_daily_time_record_ids" => superseded_dtr_ids
            }
          )
        end

        state = if @blockers.any? { |b| b["check"] == "approval_freshness" }
          "stale_or_incomplete"
        elsif covered_by_disposition
          "covered_by_late_correction_disposition"
        else
          "fresh"
        end

        {
          "passed" => @blockers.none? { |b| b["check"] == "approval_freshness" },
          "state" => state,
          "pay_period_status" => @pay_period.status,
          "client_approval_required" => client_required,
          "approval_seal_id" => approval_seal&.id,
          "commit_seal_id" => commit_seal&.id,
          "reference_seal_id" => reference_seal&.id,
          "reference_seal_stage" => reference_seal&.stage,
          "payable_revision_digest" => current_evidence.payable_revision_digest,
          "source_digest" => current_evidence.source_digest,
          "payable_revision_fresh" => payable_revision_fresh,
          "source_fresh" => source_fresh,
          "covered_by_late_correction_disposition" => covered_by_disposition,
          "superseded_daily_time_record_count" => superseded_dtr_ids.size,
          "disposition_ids" => verified_dispositions.map(&:id).sort,
          "dispositions" => verified_dispositions.map { |d| summarize_disposition(d) }
        }
      end

      def verify_late_correction_chain(seal:, current_source_digest:)
        all_dispositions = PayrollLateCorrectionDisposition.where(
          company_id: @company.id,
          pay_period_id: @pay_period.id,
          payroll_source_seal_id: seal.id
        ).includes(:target_pay_period, deliveries: :target_pay_period).order(:id).to_a

        by_base = all_dispositions.group_by(&:base_source_digest)
        chain = []
        base = seal.source_digest
        seen = Set.new
        valid = true

        while (candidates = by_base[base]) && seen.add?(base)
          if candidates.size > 1
            valid = false
            add_blocker(
              check: "approval_freshness",
              code: "invalid_late_correction_disposition",
              details: {
                "reason" => "branching_multiple_payers_for_same_source_digest",
                "disposition_ids" => candidates.map(&:id).sort
              }
            )
            break
          end

          row = candidates.first
          chain << row
          base = row.observed_source_digest
        end

        covered = chain.any? && base == current_source_digest
        return { covered: false, valid: false, dispositions: chain } unless covered

        latest_timely_date = compute_next_regular_payday
        used_corrective_target_ids = Set.new

        chain.each do |disp|
          if disp.approved_by_id.blank? || disp.approved_at.blank?
            valid = false
            add_blocker(
              check: "approval_freshness",
              code: "invalid_late_correction_disposition",
              details: { "disposition_id" => disp.id, "reason" => "missing_approval" }
            )
          end

          unless PayrollLateCorrectionDisposition::PAYING_PATHS.include?(disp.paying_path)
            valid = false
            add_blocker(
              check: "approval_freshness",
              code: "invalid_late_correction_disposition",
              details: { "disposition_id" => disp.id, "reason" => "invalid_paying_path" }
            )
          end

          if disp.deliver_by.blank? || (disp.deliver_by > latest_timely_date && !found_after_payday?(disp))
            valid = false
            add_blocker(
              check: "approval_freshness",
              code: "invalid_late_correction_disposition",
              details: {
                "disposition_id" => disp.id,
                "deliver_by" => disp.deliver_by&.iso8601,
                "latest_timely_deliver_by" => latest_timely_date.iso8601,
                "reason" => "deliver_by_not_timely"
              }
            )
          end

          if disp.overdue?(@as_of)
            valid = false
            add_blocker(
              check: "approval_freshness",
              code: "late_correction_disposition_overdue",
              details: {
                "disposition_id" => disp.id,
                "deliver_by" => disp.deliver_by.iso8601,
                "as_of" => @as_of.iso8601
              }
            )
          end

          target = disp.effective_target_pay_period
          next unless target

          if target.company_id != @company.id || target.id == @pay_period.id ||
              target.voided? || target.parallel_run? || target.retired_history? ||
              target.test_workspace_role == "baseline"
            valid = false
            add_blocker(
              check: "approval_freshness",
              code: "invalid_late_correction_disposition",
              details: {
                "disposition_id" => disp.id,
                "target_pay_period_id" => target.id,
                "reason" => "ineligible_target_pay_period"
              }
            )
          end

          if disp.paying_path == "corrective_paycheck" && !used_corrective_target_ids.add?(target.id)
            valid = false
            add_blocker(
              check: "approval_freshness",
              code: "invalid_late_correction_disposition",
              details: {
                "disposition_id" => disp.id,
                "target_pay_period_id" => target.id,
                "reason" => "corrective_paycheck_reused_across_dispositions"
              }
            )
          end

          # Enforce target pay_date <= deliver_by UNCONDITIONALLY (even when committed).
          if target.pay_date.present? && disp.deliver_by.present? && target.pay_date > disp.deliver_by
            valid = false
            add_blocker(
              check: "approval_freshness",
              code: "invalid_late_correction_disposition",
              details: {
                "disposition_id" => disp.id,
                "target_pay_period_id" => target.id,
                "target_pay_date" => target.pay_date.iso8601,
                "deliver_by" => disp.deliver_by.iso8601,
                "reason" => "target_pay_date_after_deliver_by"
              }
            )
          end
        end

        { covered: true, valid: valid, dispositions: chain }
      end

      # The original payday, the deadline PayrollSourceFreshness has always
      # used (PayrollLatePlanDeadline#original_payday).
      def compute_next_regular_payday
        PayrollLatePlanDeadline.new(@pay_period).original_payday
      end

      # A plan dated after the original payday passes only when that payday
      # had already passed on the Guam day the plan was approved, and the date
      # is within the late deadline as of that moment (W-F design 3.6). A plan
      # made in time can't use the late deadline. If the calendar was edited
      # since, so the late deadline can't be reproduced, it fails and a person
      # reviews it. Confirmations never reach here: the chain is read from the
      # seal this verifier selected by stage.
      def found_after_payday?(disp)
        return false if disp.deliver_by.blank? || disp.approved_at.blank?

        @found_after_payday ||= {}
        return @found_after_payday[disp.id] if @found_after_payday.key?(disp.id)

        deadline = PayrollLatePlanDeadline.new(@pay_period, rule_on: true, as_of: disp.approved_at)
        @found_after_payday[disp.id] = deadline.original_payday_passed? && disp.deliver_by <= deadline.late_deadline
      end

      def summarize_disposition(disp)
        target = disp.effective_target_pay_period
        {
          "disposition_id" => disp.id,
          "paying_path" => disp.paying_path,
          "deliver_by" => disp.deliver_by.iso8601,
          "approved_at" => disp.approved_at.utc.iso8601(6),
          "delivered" => disp.delivered?,
          "overdue" => disp.overdue?(@as_of),
          "target_pay_period_id" => target&.id,
          "target_pay_period_status" => target&.status,
          "target_pay_date" => target&.pay_date&.iso8601,
          "delivery_link_count" => disp.deliveries.size
        }.tap do |summary|
          # Only for a plan that needed the late deadline, so every plan
          # recorded under the old rule reports exactly as before.
          if disp.deliver_by.present? && disp.deliver_by > compute_next_regular_payday && found_after_payday?(disp)
            summary["found_after_payday"] = true
          end
        end
      end

      # Gate (e): Authoritative DB dated, method-appropriate on-time delivery/settlement evidence.
      def check_delivery_evidence
        if @stage == "pre_commit"
          return {
            "passed" => @blockers.none? { |b| b["check"] == "delivery_evidence" },
            "deferred_pre_commit" => true,
            "on_time_delivery_verified" => false,
            "delivery_deadline" => @delivery_deadline&.iso8601,
            "payable_item_count" => @payable_items.size,
            "verified_on_time_count" => 0,
            "late_remediated_count" => 0,
            "missing_or_unverified_count" => @payable_items.size,
            "items" => []
          }
        end

        unless @pay_period.committed?
          add_blocker(
            check: "delivery_evidence",
            code: "pay_period_not_committed_for_delivery",
            details: { "status" => @pay_period.status }
          )
          return {
            "passed" => false,
            "deferred_pre_commit" => false,
            "on_time_delivery_verified" => false,
            "delivery_deadline" => @delivery_deadline&.iso8601,
            "payable_item_count" => @payable_items.size,
            "verified_on_time_count" => 0,
            "late_remediated_count" => 0,
            "missing_or_unverified_count" => @payable_items.size,
            "items" => []
          }
        end

        supplemental_index = index_supplemental_delivery_evidence(@delivery_evidence_input)
        item_reports = []
        verified_on_time_count = 0
        late_remediated_count = 0
        missing_or_unverified_count = 0

        @payable_items.each do |item|
          method_name = safe_enum(item.effective_payment_delivery_method, ALLOWED_DELIVERY_METHODS)
          supplemental = supplemental_index[:by_item][item.id] || supplemental_index[:by_employee][item.employee_id]
          remediation = supplemental_index[:remediations_by_item][item.id] ||
            supplemental_index[:remediations_by_employee][item.employee_id] ||
            (supplemental if supplemental && supplemental["remediation_recorded"] == true)

          result = verify_item_delivery_evidence(
            item: item,
            method_name: method_name,
            supplemental: supplemental,
            remediation: remediation
          )
          item_reports << result

          case result.fetch("status")
          when "on_time"
            verified_on_time_count += 1
          when "late_remediated"
            late_remediated_count += 1
          else
            missing_or_unverified_count += 1
          end
        end

        on_time_delivery_verified = missing_or_unverified_count.zero? &&
          late_remediated_count.zero? &&
          verified_on_time_count == @payable_items.size &&
          @blockers.none? { |b| b["check"] == "delivery_evidence" }

        {
          "passed" => @blockers.none? { |b| b["check"] == "delivery_evidence" },
          "deferred_pre_commit" => false,
          "on_time_delivery_verified" => on_time_delivery_verified,
          "delivery_deadline" => @delivery_deadline&.iso8601,
          "payable_item_count" => @payable_items.size,
          "verified_on_time_count" => verified_on_time_count,
          "late_remediated_count" => late_remediated_count,
          "missing_or_unverified_count" => missing_or_unverified_count,
          "items" => item_reports
        }
      end

      def index_supplemental_delivery_evidence(input)
        result = {
          by_item: {},
          by_employee: {},
          remediations_by_item: {},
          remediations_by_employee: {}
        }
        return result if input.nil?

        raw = input.is_a?(Hash) ? input.deep_stringify_keys : input
        items_list = case raw
        when Array then raw
        when Hash then Array(raw["items"])
        else []
        end

        items_list.each do |entry|
          next unless entry.is_a?(Hash)

          h = entry.deep_stringify_keys
          result[:by_item][parse_int!(h["payroll_item_id"])] = h if h["payroll_item_id"].present?
          result[:by_employee][parse_int!(h["employee_id"])] = h if h["employee_id"].present?
        rescue ArgumentError, TypeError
          next
        end

        if raw.is_a?(Hash)
          Array(raw["remediations"]).each do |entry|
            next unless entry.is_a?(Hash)

            h = entry.deep_stringify_keys
            result[:remediations_by_item][parse_int!(h["payroll_item_id"])] = h if h["payroll_item_id"].present?
            result[:remediations_by_employee][parse_int!(h["employee_id"])] = h if h["employee_id"].present?
          rescue ArgumentError, TypeError
            next
          end
        end

        result
      end

      def verify_item_delivery_evidence(item:, method_name:, supplemental:, remediation:)
        if supplemental && supplemental["method"].present?
          provided_method = supplemental["method"].to_s
          if !ALLOWED_DELIVERY_METHODS.include?(provided_method) || provided_method != method_name
            add_blocker(
              check: "delivery_evidence",
              code: "delivery_method_mismatch",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "expected_method" => method_name,
                "provided_method" => safe_enum(provided_method, ALLOWED_DELIVERY_METHODS)
              }
            )
          end
        end

        db_evidence = resolve_db_delivery_evidence(item, method_name)
        if db_evidence[:blocker_code]
          add_blocker(
            check: "delivery_evidence",
            code: db_evidence[:blocker_code],
            employee_id: item.employee_id,
            payroll_item_id: item.id,
            details: db_evidence[:blocker_details] || {}
          )
          return {
            "employee_id" => item.employee_id,
            "payroll_item_id" => item.id,
            "payment_delivery_method" => method_name,
            "status" => "unverified",
            "evidence_source" => db_evidence[:source],
            "evidence_id" => nil,
            "evidence_type" => nil,
            "delivered_or_settled_on" => nil,
            "on_time" => false,
            "replacement_chain" => db_evidence[:replacement_chain]
          }
        end

        delivery_date = db_evidence[:date]
        evidence_source = db_evidence[:source]
        evidence_id = db_evidence[:evidence_id]
        evidence_type = db_evidence[:evidence_type]

        # Supplemental JSON may cross-check recorded dates (flagging conflicts)
        # or supply allowlisted late remediation, but NEVER fabricate missing DB delivery evidence.
        if supplemental && (supplemental["delivered_on"].present? || supplemental["settled_on"].present?)
          supp_date = parse_optional_date(supplemental["delivered_on"] || supplemental["settled_on"])
          if delivery_date && supp_date && delivery_date != supp_date
            add_blocker(
              check: "delivery_evidence",
              code: "delivery_evidence_date_conflict",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "recorded_date" => delivery_date.iso8601,
                "provided_date" => supp_date.iso8601
              }
            )
          end
        end

        if delivery_date.nil?
          add_blocker(
            check: "delivery_evidence",
            code: "missing_delivery_evidence",
            employee_id: item.employee_id,
            payroll_item_id: item.id,
            details: { "payment_delivery_method" => method_name }
          )
          return {
            "employee_id" => item.employee_id,
            "payroll_item_id" => item.id,
            "payment_delivery_method" => method_name,
            "status" => "missing",
            "evidence_source" => nil,
            "evidence_id" => nil,
            "evidence_type" => nil,
            "delivered_or_settled_on" => nil,
            "on_time" => false,
            "replacement_chain" => db_evidence[:replacement_chain]
          }
        end

        if delivery_date > @as_of || delivery_date > @business_today
          add_blocker(
            check: "delivery_evidence",
            code: "future_dated_delivery_evidence",
            employee_id: item.employee_id,
            payroll_item_id: item.id,
            details: {
              "delivered_or_settled_on" => delivery_date.iso8601,
              "as_of" => @as_of.iso8601
            }
          )
          return {
            "employee_id" => item.employee_id,
            "payroll_item_id" => item.id,
            "payment_delivery_method" => method_name,
            "status" => "invalid_future_date",
            "evidence_source" => evidence_source,
            "evidence_id" => evidence_id,
            "evidence_type" => evidence_type,
            "delivered_or_settled_on" => delivery_date.iso8601,
            "on_time" => false,
            "replacement_chain" => db_evidence[:replacement_chain]
          }
        end

        on_time = @delivery_deadline.present? && delivery_date <= @delivery_deadline
        status = "on_time"
        remediation_summary = nil

        unless on_time
          remediation_summary = valid_remediation_summary(remediation)
          if remediation_summary
            status = "late_remediated"
          else
            status = "late_unremediated"
            code = if remediation.is_a?(Hash) && remediation["remediation_recorded"] == true
              "invalid_delivery_remediation"
            else
              "late_delivery_without_remediation"
            end
            add_blocker(
              check: "delivery_evidence",
              code: code,
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "payment_delivery_method" => method_name,
                "delivered_or_settled_on" => delivery_date.iso8601,
                "delivery_deadline" => @delivery_deadline&.iso8601
              }
            )
          end
        end

        {
          "employee_id" => item.employee_id,
          "payroll_item_id" => item.id,
          "payment_delivery_method" => method_name,
          "status" => status,
          "evidence_source" => evidence_source,
          "evidence_id" => evidence_id,
          "evidence_type" => evidence_type,
          "delivered_or_settled_on" => delivery_date.iso8601,
          "on_time" => on_time,
          "remediation" => remediation_summary,
          "replacement_chain" => db_evidence[:replacement_chain]
        }
      end

      def resolve_db_delivery_evidence(item, method_name)
        events = item.check_events.sort_by { |e| [ e.created_at || Time.at(0), e.id.to_i ] }
        chain_info = summarize_check_chain(item, events)

        if method_name == "direct_deposit"
          confirmation = item.direct_deposit_payment_confirmation
          if confirmation&.historical_evidence_valid?
            return {
              source: "direct_deposit_payment_confirmation",
              evidence_id: confirmation.id,
              evidence_type: "ach_settlement",
              date: confirmation.settled_on,
              replacement_chain: chain_info
            }
          end
          return { source: nil, date: nil, replacement_chain: chain_info }
        end

        if item.voided?
          return {
            source: "check_event",
            blocker_code: "voided_check_without_replacement",
            blocker_details: {
              "void_event_count" => chain_info.fetch("void_event_count"),
              "replacement_event_count" => chain_info.fetch("replacement_event_count")
            },
            replacement_chain: chain_info
          }
        end

        return { source: nil, date: nil, replacement_chain: chain_info } if item.check_number.blank?

        chain_problem = validate_check_replacement_chain(item, events)
        if chain_problem
          return {
            source: "check_event",
            blocker_code: "invalid_check_replacement_chain",
            blocker_details: { "reason" => chain_problem },
            replacement_chain: chain_info.merge("chain_valid" => false)
          }
        end

        current_events = events.select { |e| e.check_number == item.check_number }
        head = current_events.reverse.find { |e| e.event_type.in?(%w[delivered voided replaced reprinted]) }
        reconciliation_status = CheckReconciliationStatus.for(item)

        if head&.event_type == "delivered" && head.historical_delivery_evidence_valid? &&
            reconciliation_status.in?(%w[issued cleared])
          ev_type = head.evidence_type.present? ? safe_enum(head.evidence_type, ALLOWED_EVIDENCE_TYPES) : "check_delivery"
          return {
            source: "check_event",
            evidence_id: head.id,
            evidence_type: ev_type,
            date: head.effective_on,
            replacement_chain: chain_info.merge("chain_valid" => true)
          }
        end

        if reconciliation_status == "replacement_required"
          return {
            source: "check_event",
            blocker_code: "invalid_check_replacement_chain",
            blocker_details: { "reason" => "replacement_required" },
            replacement_chain: chain_info.merge("chain_valid" => false)
          }
        end

        { source: nil, date: nil, replacement_chain: chain_info }
      end

      # Validates paper-check void/replacement/reprint/delivery ordering end-to-end:
      # (a) Every `voided` event must pair 1:1 with a distinct subsequent `replaced`
      #     or `reprinted` event (no orphaned or unmatched void).
      # (b) Every `reprinted` / `replaced` event must pair 1:1 with a distinct prior
      #     `voided` event (no reprint/replacement without voiding the superseded check first).
      # (c) The governing `delivered` event must be on the final/current check number
      #     and occur strictly AFTER the last `reprinted` / `replaced` event by order
      #     and timestamp.
      # (d) No earlier check number may remain delivered without a subsequent void.
      def validate_check_replacement_chain(item, events)
        current_number = item.check_number
        events_by_check = events.group_by(&:check_number)
        indexed = events.each_with_index.to_a

        void_entries = indexed.select { |e, _| e.event_type == "voided" }
        reissue_entries = indexed.select { |e, _| e.event_type.in?(%w[replaced reprinted]) }

        void_entries.each do |void_evt, _|
          return "voided_current_check_number" if void_evt.check_number == current_number
        end

        # Strict 1:1 chronological pairing between each void and its reissue event.
        # Every reissue must resolve an explicit non-blank origin check number matching
        # an unclaimed prior voided check number (never matching an arbitrary void).
        unclaimed_voids = void_entries.dup
        reissue_entries.each_with_index do |(reissue_evt, reissue_idx), pos|
          expected_origin = reissue_origin_check_number(item, reissue_evt, is_last: pos == reissue_entries.size - 1)
          return "reprint_missing_origin" if expected_origin.blank?

          match = unclaimed_voids.reverse.find do |v_evt, v_idx|
            next false unless v_idx < reissue_idx
            next false if v_evt.created_at.present? && reissue_evt.created_at.present? && v_evt.created_at > reissue_evt.created_at
            next false unless v_evt.check_number == expected_origin

            true
          end
          return "reprint_or_replacement_without_prior_void" unless match

          unclaimed_voids.delete(match)
        end

        return "void_without_replacement_or_reprint" if unclaimed_voids.any?

        # Validate explicit replaced_check_number linkage.
        if item.replaced_check_number.present?
          return "replaced_check_matches_current" if item.replaced_check_number == current_number

          old_void_idx = indexed.find { |e, _| e.check_number == item.replaced_check_number && e.event_type == "voided" }&.last
          return "replaced_check_not_voided" if old_void_idx.nil?

          rep_idx = indexed.find { |e, _| e.check_number == current_number && e.event_type == "replaced" }&.last
          return "missing_replacement_event_on_successor" if rep_idx.nil? || rep_idx <= old_void_idx
        end

        # Validate explicit reprint_of_check_number linkage.
        if item.reprint_of_check_number.present?
          return "reprint_check_matches_current" if item.reprint_of_check_number == current_number

          old_void_idx = indexed.find { |e, _| e.check_number == item.reprint_of_check_number && e.event_type == "voided" }&.last
          return "reprint_origin_not_voided" if old_void_idx.nil?

          reprint_idx = indexed.find do |e, _|
            e.event_type == "reprinted" &&
              (e.check_number == current_number || e.check_number == item.reprint_of_check_number)
          end&.last
          return "missing_reprint_event" if reprint_idx.nil? || reprint_idx <= old_void_idx
        end

        # (c) Delivery must apply to final/current check_number AFTER the last reprint/replacement.
        if reissue_entries.any?
          last_reissue_evt, last_reissue_idx = reissue_entries.last
          current_delivered = indexed.select { |e, _| e.check_number == current_number && e.event_type == "delivered" }
          if current_delivered.empty?
            any_delivered = indexed.any? { |e, _| e.event_type == "delivered" }
            return any_delivered ? "delivery_precedes_subsequent_reprint" : "replacement_successor_not_delivered"
          end

          delivered_evt, delivered_idx = current_delivered.last
          if delivered_idx <= last_reissue_idx ||
              (delivered_evt.created_at.present? && last_reissue_evt.created_at.present? &&
                delivered_evt.created_at < last_reissue_evt.created_at)
            return "delivery_precedes_subsequent_reprint"
          end
        end

        # (d) No earlier check number may remain delivered without a subsequent void.
        events_by_check.each do |check_num, check_evts|
          next if check_num == current_number

          last_lifecycle = check_evts.reverse.find { |e| e.event_type.in?(%w[delivered voided]) }
          return "prior_check_delivered_without_void" if last_lifecycle&.event_type == "delivered"
        end

        nil
      end

      def reissue_origin_check_number(item, reissue_evt, is_last:)
        details = reissue_evt.details.is_a?(Hash) ? reissue_evt.details : {}
        from_details = details["original_check_number"].presence ||
          details["replaced_check_number"].presence ||
          details["reprint_of_check_number"].presence
        return from_details.to_s if from_details

        return nil unless is_last && reissue_evt.check_number == item.check_number

        if reissue_evt.event_type == "replaced"
          item.replaced_check_number.presence
        elsif reissue_evt.event_type == "reprinted"
          item.reprint_of_check_number.presence
        end
      end

      def summarize_check_chain(item, events)
        {
          "total_event_count" => events.size,
          "void_event_count" => events.count { |e| e.event_type == "voided" },
          "replacement_event_count" => events.count { |e| e.event_type == "replaced" },
          "reprint_event_count" => events.count { |e| e.event_type == "reprinted" },
          "has_replaced_check" => item.replaced_check_number.present?,
          "has_reprint_check" => item.reprint_of_check_number.present?
        }
      end

      # Strict closed-enum allowlist for remediation codes (zero free-text PII).
      def valid_remediation_summary(remediation)
        return nil unless remediation.is_a?(Hash) && remediation["remediation_recorded"] == true

        code = remediation["remediation_code"].to_s.strip
        return nil unless ALLOWED_REMEDIATION_CODES.include?(code)

        remediated_on = parse_optional_date(remediation["remediated_on"])
        return nil unless remediated_on && remediated_on <= @as_of && remediated_on <= @business_today

        {
          "remediation_code" => code,
          "remediated_on" => remediated_on.iso8601
        }
      end

      def safe_enum(value, allowlist)
        str = value.to_s
        allowlist.include?(str) ? str : "not_allowlisted"
      end

      def parse_optional_date(value)
        return nil if value.blank?

        parse_date!(value, "date")
      rescue ArgumentError
        nil
      end
    end
  end
end
