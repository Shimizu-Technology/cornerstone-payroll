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
    # Verifies five fail-closed gates with zero DB writes, zero outbound side
    # effects, and strictly zero PII in any output:
    #   a) Boundary & native-source ownership (`pay_period.start_date >= native_effective_on`,
    #      valid `NativeTimePayApplication` / verified native hours linkage, zero regular
    #      external batch imports claiming `>= native_effective_on`, allowing only explicitly
    #      bounded legacy carryover/correction allocations with a unique paying path).
    #   b) Spanning-workweek regular/OT reconciliation across `native_effective_on` using
    #      authoritative prior-week legacy hours + native hours in BigDecimal to exact
    #      hundredths (fails closed with `missing_spanning_workweek_evidence` whenever
    #      `native_effective_on` falls mid-workweek and authoritative prior-week evidence
    #      is absent).
    #   c) Gross pay, taxes, deductions, net pay, and carried legacy-adjustment money
    #      reconciliation down to $0.00 unexplained diff using BigDecimal.
    #   d) Fresh approval on the final payable revision and stale-commit/release hold
    #      via `PayrollSourceSeal` / `PayrollSourceFreshness`, failing closed with
    #      `stale_approval_after_correction` unless covered by a verified, approved,
    #      timely, single-payer `PayrollLateCorrectionDisposition` recovery route.
    #   e) Dated, method-appropriate on-time delivery or settlement evidence for every
    #      payable `PayrollItem` (paper check delivery accounting for void/replacement
    #      chains, or ACH `DirectDepositPaymentConfirmation` settlement date) on or
    #      before `delivery_deadline` (default `pay_period.pay_date`).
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
      DEFAULT_WEEKLY_OT_HOURS = BigDecimal("40")
      DEFAULT_WORKWEEK_START_WEEKDAY = 0 # Sunday
      REMEDIATION_CODE_PATTERN = /\A[a-z0-9][a-z0-9_.-]{1,63}\z/i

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
        @as_of = as_of.nil? ? PayrollBusinessClock.today : parse_date!(as_of, "as_of")
        @delivery_deadline = if delivery_deadline.nil?
          @pay_period.pay_date
        else
          parse_date!(delivery_deadline, "delivery_deadline")
        end
        @blockers = []
      end

      def call
        @blockers = []
        @active_items = load_active_items
        @payable_items = @active_items.select { |item| item.net_pay.to_d.positive? }
        @zero_net_items = @active_items.reject { |item| item.net_pay.to_d.positive? }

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
            "total_deductions" => money_report.dig("totals", "deductions"),
            "total_net_pay" => money_report.dig("totals", "net_pay"),
            "total_legacy_adjustments" => money_report.dig("totals", "legacy_adjustments_applied")
          },
          "blockers" => sorted_blockers
        )

        report_sha256 = Digest::SHA256.hexdigest(JSON.generate(body))
        body.merge("report_sha256" => report_sha256)
      end

      alias verify call

      private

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

      def parse_decimal(value)
        return nil if value.nil? || (value.is_a?(String) && value.strip.empty?)

        decimal = BigDecimal(value.to_s, exception: false)
        decimal&.finite? ? decimal : nil
      end

      def parse_int!(value)
        return value if value.is_a?(Integer)

        Integer(value.to_s.strip, 10)
      end

      def line_amount(value)
        return PayrollEarningsRounding.line_amount(value) if defined?(PayrollEarningsRounding)

        decimal = parse_decimal(value) || ZERO
        decimal.round(2, :half_up)
      end

      def fmt_dec(value)
        format("%.2f", (value || ZERO).to_d.round(2))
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
            payroll_time_allocations: :daily_time_record,
            time_tracking_entry_allocations: :time_tracking_import,
            time_tracking_manual_allocations: :time_tracking_source
          )
          .order(:employee_id, :id)
          .reject { |item| legacy_empty_ids.include?(item.id) }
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

      # Guard optional not-yet-merged Phase 3 constant cleanly via defined? seam.
      def check_period_ownership_fence
        unless defined?(::TimekeepingPeriodOwnershipFence)
          return {
            "available" => false,
            "checked" => false,
            "status" => "not_present",
            "fence_ids" => []
          }
        end

        fence_class = ::TimekeepingPeriodOwnershipFence
        unless fence_class.respond_to?(:table_exists?) && fence_class.table_exists?
          return {
            "available" => true,
            "checked" => false,
            "status" => "table_absent",
            "fence_ids" => []
          }
        end

        scope = fence_class.where(company_id: @company.id)
        scope = scope.where(status: "active") if fence_class.column_names.include?("status")
        rows = scope.order(:id).to_a

        conflicts = []
        rows.each do |row|
          if row.respond_to?(:pay_period_id) && row.pay_period_id.present? && row.pay_period_id == @pay_period.id
            owner = row.respond_to?(:source_owner) ? row.source_owner : (row.respond_to?(:owner) ? row.owner : nil)
            if owner.present? && !owner.to_s.in?(%w[native native_time payroll_time])
              conflicts << { "fence_id" => row.id, "owner" => owner.to_s }
            end
          end
          fence_date = if row.respond_to?(:native_effective_on)
            row.native_effective_on
          elsif row.respond_to?(:effective_on)
            row.effective_on
          end
          if fence_date.present? && fence_date.to_date > @pay_period.start_date
            conflicts << { "fence_id" => row.id, "fence_effective_on" => fence_date.to_date.iso8601 }
          end
        end

        if conflicts.any?
          add_blocker(
            check: "period_ownership_fence",
            code: "period_ownership_fence_conflict",
            details: { "conflicts" => conflicts }
          )
        end

        {
          "available" => true,
          "checked" => true,
          "status" => conflicts.empty? ? "passed" : "conflict",
          "fence_ids" => rows.map(&:id).sort,
          "conflict_count" => conflicts.size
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
        else
          nil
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

        # Inspect external TimeTrackingImport records on this pay period.
        period_imports = TimeTrackingImport.where(company_id: @company.id, pay_period_id: @pay_period.id)
          .where(status: "applied")
          .order(:id).to_a

        disallowed_import_ids = []
        period_imports.each do |imp|
          next if imp.supplemental_batch?

          if imp.end_date >= @native_effective_on || imp.fetch_end_date >= @native_effective_on
            disallowed_import_ids << imp.id
            add_blocker(
              check: "boundary_ownership",
              code: "external_batch_claims_native_time",
              details: {
                "time_tracking_import_id" => imp.id,
                "import_start_date" => imp.start_date.iso8601,
                "import_end_date" => imp.end_date.iso8601
              }
            )
          end
        end

        # Check company-wide external entry allocations claiming dates in this native period (>= native_effective_on).
        native_window_start = [ @pay_period.start_date, @native_effective_on ].max
        cross_period_external_claims = if native_window_start <= @pay_period.end_date
          TimeTrackingEntryAllocation.joins(:pay_period, :payroll_item)
            .where(company_id: @company.id, original_work_date: native_window_start..@pay_period.end_date)
            .where(payroll_items: { payroll_reversed_at: nil })
            .where(pay_periods: { parallel_run: false })
            .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
            .where.not(pay_periods: { status: "retired_history" })
            .where.not(pay_period_id: @pay_period.id)
            .order(:id)
            .pluck(:id, :pay_period_id, :employee_id, :original_work_date)
        else
          []
        end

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

        # Inspect allocations on each active item in this pay period.
        allowed_carryover_by_item = {}
        native_linked_item_count = 0
        hourly_with_hours_count = 0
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
                  "source_kind" => alloc.source_kind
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
                  "source_kind" => alloc.source_kind,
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
                  "source_kind" => alloc.source_kind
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

          has_native_linkage = native_allocs.any? ||
            (item.hours_source_key == Timekeeping::NativePayApply::SOURCE_KEY &&
              item.timekeeping_source == Timekeeping::NativePayApply::TIMEKEEPING_SOURCE)
          native_linked_item_count += 1 if has_native_linkage

          next unless item.hourly?

          total_worked_and_ot = item.hours_worked.to_d + item.overtime_hours.to_d
          next unless total_worked_and_ot.positive?

          hourly_with_hours_count += 1
          carryover_total = allowed_reg + allowed_ot
          purely_legacy_carryover = carryover_total.positive? && total_worked_and_ot == carryover_total

          if !has_native_linkage && !purely_legacy_carryover
            if item.hours_source_key.present? && item.hours_source_key != Timekeeping::NativePayApply::SOURCE_KEY
              add_blocker(
                check: "boundary_ownership",
                code: "unverified_non_native_hours_source",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: { "hours_source_key" => item.hours_source_key }
              )
            else
              add_blocker(
                check: "boundary_ownership",
                code: "missing_native_time_linkage",
                employee_id: item.employee_id,
                payroll_item_id: item.id,
                details: { "hours_source_key" => item.hours_source_key }
              )
            end
          end
        end

        if hourly_with_hours_count.positive? && latest_application.nil? && native_linked_item_count.zero?
          add_blocker(
            check: "boundary_ownership",
            code: "missing_native_time_linkage",
            details: { "hourly_items_with_hours_count" => hourly_with_hours_count }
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

      def parse_explicit_spanning_workweek_evidence(input, spanning_ww_start:, prior_week_end:, daily_threshold:)
        raw = input.is_a?(Hash) ? input.deep_stringify_keys : input
        if raw.is_a?(Hash) && raw.key?("authoritative") && raw["authoritative"] == false
          return { source: "explicit_unverified", authoritative: false, reason: "marked_non_authoritative", employees: {}, batch_ids: [] }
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
        case raw
        when Array
          raw.map do |entry|
            h = entry.is_a?(Hash) ? entry.deep_stringify_keys : nil
            return nil unless h && h["employee_id"].present?

            [ h["employee_id"], h ]
          end
        when Hash
          if raw.key?("employees")
            sub = raw["employees"]
            return extract_spanning_employee_entries(sub) if sub.is_a?(Array)
            return sub.to_a if sub.is_a?(Hash)

            nil
          else
            meta_keys = %w[authoritative source_batch_id evidence_sha256 workweek_started_on]
            emp_pairs = raw.reject { |k, _| meta_keys.include?(k) }
            emp_pairs.to_a
          end
        end
      end

      def parse_spanning_employee_entry(employee_id:, payload:, spanning_ww_start:, prior_week_end:, daily_threshold:)
        data = if payload.is_a?(Hash)
          payload.deep_stringify_keys
        else
          { "prior_worked_hours" => payload }
        end

        if data.key?("days")
          day_hours = Hash.new(ZERO)
          Array(data["days"]).each do |day_entry|
            day_h = day_entry.is_a?(Hash) ? day_entry.deep_stringify_keys : {}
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
              parse_decimal(day_h["hours"] || day_h["worked_hours"])
            elsif day_h.key?("regular_hours") || day_h.key?("overtime_hours")
              reg = parse_decimal(day_h["regular_hours"]) || ZERO
              ot = parse_decimal(day_h["overtime_hours"]) || ZERO
              reg + ot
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

          return { mode: :days, days: day_hours, total_hours: day_hours.values.sum(ZERO).round(2) }
        end

        if daily_threshold.present?
          add_blocker(
            check: "spanning_workweek",
            code: "invalid_spanning_workweek_evidence",
            employee_id: employee_id,
            details: { "reason" => "daily_breakdown_required_for_daily_overtime_threshold" }
          )
          return nil
        end

        raw_hours = if data.key?("prior_regular_hours")
          data["prior_regular_hours"]
        elsif data.key?("prior_worked_hours")
          data["prior_worked_hours"]
        elsif data.key?("legacy_hours")
          data["legacy_hours"]
        end

        hours = parse_decimal(raw_hours)
        if hours.nil? || hours.negative? || hours > BigDecimal("168")
          add_blocker(
            check: "spanning_workweek",
            code: "invalid_spanning_workweek_evidence",
            employee_id: employee_id,
            details: { "reason" => "invalid_aggregate_hours" }
          )
          return nil
        end

        { mode: :aggregate, prior_regular_hours: hours.round(2), total_hours: hours.round(2) }
      rescue ArgumentError
        add_blocker(
          check: "spanning_workweek",
          code: "invalid_spanning_workweek_evidence",
          employee_id: employee_id,
          details: { "reason" => "invalid_work_date" }
        )
        nil
      end

      def load_db_spanning_workweek_evidence(spanning_ww_start:, prior_week_end:)
        finalized_imports = TimeTrackingImport.joins(:pay_period)
          .where(company_id: @company.id, status: "applied")
          .where.not(external_batch_id: nil)
          .where(pay_periods: { status: "committed", parallel_run: false })
          .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
          .where("time_tracking_imports.fetch_start_date <= ? AND time_tracking_imports.fetch_end_date >= ?",
            spanning_ww_start, prior_week_end)
          .order(:id).to_a

        if finalized_imports.empty?
          return { source: "none", authoritative: false, reason: "no_finalized_legacy_batch_covering_span", employees: {}, batch_ids: [] }
        end

        allocations = TimeTrackingEntryAllocation.joins(:pay_period, :payroll_item)
          .where(
            company_id: @company.id,
            time_tracking_import_id: finalized_imports.map(&:id),
            original_work_date: spanning_ww_start..prior_week_end
          )
          .where(payroll_items: { payroll_reversed_at: nil })
          .where(pay_periods: { status: "committed", parallel_run: false })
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
          batch_ids: finalized_imports.map(&:id).sort,
          covers_zero_hour_employees: true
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

        # Include any native days earlier in the first workweek (when workweek starts >= native_effective_on
        # and before pay_period.start_date) from current native DailyTimeRecord rows.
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

        # Determine if employee is exempt (hourly should be nonexempt, but honor confirmed profile if present).
        work_profile = EmployeeWorkProfile.for_date(item.employee_id, @pay_period.start_date)
        exempt = work_profile&.confirmed? == true && work_profile.exempt? == true

        has_native_days_in_span = spans_workweek && native_days.keys.any? do |d|
          d >= @native_effective_on && d <= spanning_ww_end && native_days[d].positive?
        end

        prior_entry = nil
        prior_hours_total = ZERO
        if spans_workweek && !exempt
          if prior_evidence[:authoritative]
            if prior_evidence[:employees].key?(item.employee_id)
              prior_entry = prior_evidence[:employees].fetch(item.employee_id)
              prior_hours_total = prior_entry[:total_hours].to_d
            elsif prior_evidence[:covers_zero_hour_employees]
              prior_entry = { mode: :days, days: {}, total_hours: ZERO }
            elsif has_native_days_in_span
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
        end

        # Group all native days by workweek start and run BigDecimal weekly OT allocation.
        workweek_starts = native_days.keys.map { |d| workweek_start_for(d, starts_on_weekday) }.uniq.sort
        expected_native_reg = ZERO
        expected_native_ot = ZERO
        spanning_ww_native_reg = ZERO
        spanning_ww_native_ot = ZERO

        workweek_starts.each do |ww_start|
          ww_end = ww_start + 6.days
          cumulative_reg = ZERO

          if spans_workweek && ww_start == spanning_ww_start && prior_entry
            if prior_entry[:mode] == :days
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
            else
              cumulative_reg = [ prior_entry[:prior_regular_hours].to_d, weekly_threshold ].min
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

        if reg_variance != ZERO || ot_variance != ZERO
          # Only emit hours mismatch if spanning evidence was authoritative (or not needed),
          # or if the mismatch exists even on non-spanning workweeks.
          if !spans_workweek || prior_evidence[:authoritative]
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

      # Gate (c): Gross, taxes, deductions, net pay, and legacy adjustments money reconciliation ($0.00 diff).
      def check_money_reconciliation(boundary_report)
        allowed_carryover_by_item = boundary_report.fetch("_allowed_carryover_by_item")
        total_gross = ZERO
        total_taxes = ZERO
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

          non_taxable_additions = (
            item.non_taxable_pay.to_d +
            item.non_taxable_payroll_adjustments_total.to_d +
            item.non_taxable_payroll_field_entries_total.to_d
          ).round(2)

          gross_diff = compute_gross_diff(item)
          if gross_diff != ZERO
            add_blocker(
              check: "money_reconciliation",
              code: "gross_pay_reconciliation_mismatch",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "actual_gross_pay" => fmt_dec(actual_gross),
                "gross_pay_diff" => fmt_dec(gross_diff)
              }
            )
          end

          expected_deductions = compute_expected_deductions(item, taxes_total)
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
                "deductions_diff" => fmt_dec(deductions_diff)
              }
            )
          end

          raw_expected_net = (actual_gross - actual_deductions + non_taxable_additions).round(2)
          expected_net = !item.correction_entry? && raw_expected_net.negative? ? ZERO : raw_expected_net
          net_diff = (actual_net - expected_net).round(2)
          if net_diff != ZERO
            add_blocker(
              check: "money_reconciliation",
              code: "net_pay_reconciliation_mismatch",
              employee_id: item.employee_id,
              payroll_item_id: item.id,
              details: {
                "actual_net_pay" => fmt_dec(actual_net),
                "expected_net_pay" => fmt_dec(expected_net),
                "net_pay_diff" => fmt_dec(net_diff)
              }
            )
          end

          total_gross += actual_gross
          total_taxes += taxes_total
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
            "deductions" => fmt_dec(total_deductions),
            "non_taxable_additions" => fmt_dec(total_non_taxable),
            "net_pay" => fmt_dec(total_net),
            "legacy_adjustments_expected" => legacy_recon.fetch("expected_total"),
            "legacy_adjustments_applied" => legacy_recon.fetch("applied_total"),
            "unexplained_gross_diff" => fmt_dec(total_abs_gross_diff),
            "unexplained_deductions_diff" => fmt_dec(total_abs_deductions_diff),
            "unexplained_net_diff" => fmt_dec(total_abs_net_diff),
            "unexplained_legacy_adjustment_diff" => legacy_recon.fetch("unexplained_diff")
          },
          "legacy_adjustments" => legacy_recon,
          "items" => item_reports
        }
      end

      def compute_gross_diff(item)
        actual_gross = item.gross_pay.to_d.round(2)
        diffs = []

        if item.hourly?
          wage_pay = if item.wage_rate_hours.present?
            item.wage_rate_hours.sum(ZERO) do |entry|
              rate = BigDecimal(entry["rate"].to_s)
              line_amount(BigDecimal(entry["regular_hours"].to_s) * rate) +
                line_amount(BigDecimal(entry["overtime_hours"].to_s) * rate * OVERTIME_MULTIPLIER) +
                line_amount(BigDecimal(entry["holiday_hours"].to_s) * rate) +
                line_amount(BigDecimal(entry["pto_hours"].to_s) * rate)
            end
          else
            rate = item.pay_rate.to_d
            line_amount(item.hours_worked.to_d * rate) +
              line_amount(item.overtime_hours.to_d * rate * OVERTIME_MULTIPLIER) +
              line_amount(item.holiday_hours.to_d * rate) +
              line_amount(item.pto_hours.to_d * rate)
          end

          custom_earnings_sum = Array(item.custom_earnings).sum(ZERO) { |ce| line_amount(ce["amount"]) }
          expected_gross = (
            wage_pay +
            item.reported_tips.to_d +
            item.bonus.to_d +
            item.service_charge_wages.to_d +
            custom_earnings_sum +
            item.taxable_payroll_adjustments_total.to_d +
            item.taxable_payroll_field_entries_total.to_d
          ).round(2)
          diffs << (actual_gross - expected_gross).round(2)
        end

        if item.payroll_item_earnings.any?
          non_taxable_cats = defined?(PayrollEarningsRounding) ? PayrollEarningsRounding::NON_TAXABLE_CATEGORIES : %w[non_taxable reimbursement]
          taxable_earnings_sum = item.payroll_item_earnings
            .reject { |e| e.category.in?(non_taxable_cats) }
            .sum(ZERO) { |e| e.amount.to_d }
            .round(2)
          diffs << (actual_gross - taxable_earnings_sum).round(2)
        end

        diffs.find { |d| d != ZERO } || ZERO
      end

      def compute_expected_deductions(item, taxes_total)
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
          taxes_total +
          item.retirement_payment.to_d +
          item.roth_retirement_payment.to_d +
          itemized_pre_tax +
          item.pre_tax_payroll_adjustments_total.to_d +
          post_tax_deductions +
          item.custom_deductions_total.to_d +
          item.post_tax_payroll_adjustments_total.to_d +
          item.tips_paid_out.to_d
        ).round(2)
      end

      def reconcile_legacy_adjustments(allowed_carryover_by_item)
        items_by_employee = @active_items.index_by(&:employee_id)

        if @legacy_adjustments_input.nil?
          carryover_dollars = @active_items.sum(ZERO) do |item|
            carryover = allowed_carryover_by_item.fetch(item.id, { regular_hours: ZERO, overtime_hours: ZERO })
            carryover_hours_dollars(item, carryover)
          end
          return {
            "count" => 0,
            "expected_total" => fmt_dec(carryover_dollars),
            "applied_total" => fmt_dec(carryover_dollars),
            "unexplained_diff" => fmt_dec(ZERO),
            "entries" => []
          }
        end

        entries = Array(@legacy_adjustments_input).map { |e| e.is_a?(Hash) ? e.deep_stringify_keys : {} }
        seen_references = Set.new
        expected_total = ZERO
        applied_total = ZERO
        abs_diff_total = ZERO
        results = []

        entries.each_with_index do |entry, index|
          emp_id = parse_int!(entry["employee_id"])
          amount = parse_decimal(entry["amount"])
          orig_date = entry["original_work_date"].present? ? parse_date!(entry["original_work_date"], "legacy_adjustments.original_work_date") : nil
          ref_id = entry["reference_id"].to_s.strip.presence
          kind = entry["kind"].to_s.strip.presence || "any"

          if amount.nil?
            add_blocker(
              check: "money_reconciliation",
              code: "legacy_adjustment_money_mismatch",
              employee_id: emp_id,
              details: { "entry_index" => index, "reason" => "invalid_amount" }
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
          applied = item ? applied_legacy_adjustment_amount(item, entry, kind, allowed_carryover_by_item) : ZERO
          diff = (applied - amount.round(2)).round(2)

          expected_total += amount.round(2)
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
                "kind" => kind,
                "expected_amount" => fmt_dec(amount),
                "applied_amount" => fmt_dec(applied),
                "diff" => fmt_dec(diff)
              }
            )
          end

          results << {
            "employee_id" => emp_id,
            "payroll_item_id" => item&.id,
            "original_work_date" => orig_date.iso8601,
            "kind" => kind,
            "reference_sha256" => ref_id ? Digest::SHA256.hexdigest(ref_id) : nil,
            "expected_amount" => fmt_dec(amount),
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
          "count" => entries.size,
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

      def applied_legacy_adjustment_amount(item, entry, kind, allowed_carryover_by_item)
        label = entry["label"].to_s.strip.presence
        if label
          adj_match = item.active_payroll_adjustments
            .select { |row| row["label"].to_s.strip == label }
            .sum(ZERO) { |row| BigDecimal(row["amount"].to_s) }
          return adj_match.round(2) if adj_match.nonzero?

          ce_match = Array(item.custom_earnings)
            .select { |row| row["label"].to_s.strip == label }
            .sum(ZERO) { |row| line_amount(row["amount"]) }
          return ce_match.round(2) if ce_match.nonzero?

          cd_match = Array(item.custom_deductions)
            .select { |row| row["label"].to_s.strip == label }
            .sum(ZERO) { |row| BigDecimal(row["amount"].to_s) }
          return cd_match.round(2) if cd_match.nonzero?
        end

        carryover = allowed_carryover_by_item.fetch(item.id, { regular_hours: ZERO, overtime_hours: ZERO })
        carryover_pay = carryover_hours_dollars(item, carryover)
        custom_earnings_sum = Array(item.custom_earnings).sum(ZERO) { |ce| line_amount(ce["amount"]) }

        case kind
        when "carryover_hours"
          carryover_pay
        when "taxable_addition"
          (item.taxable_payroll_adjustments_total.to_d + item.taxable_payroll_field_entries_total.to_d + custom_earnings_sum + item.bonus.to_d).round(2)
        when "non_taxable_addition"
          (item.non_taxable_pay.to_d + item.non_taxable_payroll_adjustments_total.to_d + item.non_taxable_payroll_field_entries_total.to_d).round(2)
        when "pre_tax_deduction"
          (item.pre_tax_payroll_adjustments_total.to_d + item.pre_tax_payroll_field_entries_total.to_d).round(2)
        when "post_tax_deduction"
          (item.post_tax_payroll_adjustments_total.to_d + item.post_tax_payroll_field_entries_total.to_d + item.custom_deductions_total.to_d).round(2)
        else
          (
            carryover_pay +
            item.taxable_payroll_adjustments_total.to_d +
            item.non_taxable_payroll_adjustments_total.to_d +
            item.non_taxable_pay.to_d +
            custom_earnings_sum +
            item.bonus.to_d
          ).round(2)
        end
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

        staff_seal = if @pay_period.approved_at
          PayrollSourceSeal.where(
            company_id: @company.id,
            pay_period_id: @pay_period.id,
            stage: "staff_approval",
            sealed_at: @pay_period.approved_at
          ).order(id: :desc).first
        end
        staff_seal ||= PayrollSourceSeal.where(
          company_id: @company.id,
          pay_period_id: @pay_period.id,
          stage: "staff_approval"
        ).order(id: :desc).first

        current_package = @pay_period.payroll_review_packages.current.order(revision: :desc).first
        client_seal = if client_required && current_package&.approved?
          PayrollSourceSeal.where(
            company_id: @company.id,
            pay_period_id: @pay_period.id,
            stage: "client_approval",
            payroll_review_package_id: current_package.id
          ).order(id: :desc).first
        end

        commit_seal = PayrollSourceSeal.where(
          company_id: @company.id,
          pay_period_id: @pay_period.id,
          stage: "commit"
        ).order(id: :desc).first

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

        approval_seal = client_required ? client_seal : staff_seal
        if approval_seal.nil?
          add_blocker(
            check: "approval_freshness",
            code: "missing_approval_seal",
            details: { "expected_stage" => client_required ? "client_approval" : "staff_approval" }
          )
        end

        if @pay_period.committed? && commit_seal.nil?
          add_blocker(
            check: "approval_freshness",
            code: "missing_commit_seal",
            details: { "pay_period_status" => @pay_period.status }
          )
        end

        reference_seal = @pay_period.committed? ? (commit_seal || approval_seal) : approval_seal

        # Check timestamps for post-approval recalculation or re-apply without fresh approval.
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

        if @pay_period.committed? && approval_seal && commit_seal &&
            approval_seal.source_digest != commit_seal.source_digest
          pre_commit_chain = verify_late_correction_chain(
            seal: approval_seal,
            current_source_digest: commit_seal.source_digest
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

        # Verify allocated native DailyTimeRecords were not superseded unless covered by a valid late-correction route.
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

          if disp.deliver_by.blank? || disp.deliver_by > latest_timely_date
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

          if !disp.delivered? && target.pay_date.present? && disp.deliver_by.present? && target.pay_date > disp.deliver_by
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

      def compute_next_regular_payday
        following = PayPeriod.where(
          company_id: @company.id,
          cycle: "regular",
          run_purpose: "regular",
          correction_status: nil,
          parallel_run: false
        )
          .where("test_workspace_role IS NULL OR test_workspace_role <> 'baseline'")
          .where.not(status: "retired_history")
          .where("start_date > ?", @pay_period.end_date)
          .order(:start_date, :id)
          .first
        return following.pay_date if following&.pay_date

        (@pay_period.pay_date || @pay_period.end_date) + (@pay_period.end_date - @pay_period.start_date + 1).to_i.days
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
          "delivery_link_count" => disp.deliveries.size
        }
      end

      # Gate (e): Dated method-appropriate on-time delivery/settlement evidence.
      def check_delivery_evidence
        if @stage == "pre_commit"
          return {
            "passed" => true,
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
          method_name = item.effective_payment_delivery_method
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
        if supplemental && supplemental["method"].present? && supplemental["method"].to_s != method_name
          add_blocker(
            check: "delivery_evidence",
            code: "delivery_method_mismatch",
            employee_id: item.employee_id,
            payroll_item_id: item.id,
            details: {
              "expected_method" => method_name,
              "provided_method" => supplemental["method"].to_s
            }
          )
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
            "delivered_or_settled_on" => nil,
            "on_time" => false,
            "replacement_chain" => db_evidence[:replacement_chain]
          }
        end

        delivery_date = db_evidence[:date]
        evidence_source = db_evidence[:source]
        evidence_id = db_evidence[:evidence_id]
        evidence_type = db_evidence[:evidence_type]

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
          elsif delivery_date.nil? && supp_date &&
              supplemental["authoritative"] == true &&
              supplemental["method"].to_s == method_name
            delivery_date = supp_date
            evidence_source = "supplemental_authoritative"
            evidence_type = supplemental["evidence_type"].to_s.presence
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

        if delivery_date > @as_of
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
            add_blocker(
              check: "delivery_evidence",
              code: "late_delivery_without_remediation",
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
        if method_name == "direct_deposit"
          confirmation = item.direct_deposit_payment_confirmation
          chain_info = summarize_check_chain(item)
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

        chain_info = summarize_check_chain(item)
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

        events = item.check_events.sort_by { |e| [ e.created_at || Time.at(0), e.id.to_i ] }
        current_events = events.select { |e| e.check_number == item.check_number }
        head = current_events.reverse.find { |e| e.event_type.in?(%w[delivered voided replaced]) }

        if head&.event_type == "delivered" && head.historical_delivery_evidence_valid?
          return {
            source: "check_event",
            evidence_id: head.id,
            evidence_type: head.evidence_type || "check_delivery",
            date: head.effective_on,
            replacement_chain: chain_info
          }
        end

        { source: nil, date: nil, replacement_chain: chain_info }
      end

      def summarize_check_chain(item)
        events = item.check_events.to_a
        {
          "total_event_count" => events.size,
          "void_event_count" => events.count { |e| e.event_type == "voided" },
          "replacement_event_count" => events.count { |e| e.event_type == "replaced" },
          "reprint_event_count" => events.count { |e| e.event_type == "reprinted" },
          "has_replaced_check" => item.replaced_check_number.present?,
          "has_reprint_check" => item.reprint_of_check_number.present?
        }
      end

      def valid_remediation_summary(remediation)
        return nil unless remediation.is_a?(Hash) && remediation["remediation_recorded"] == true

        code = remediation["remediation_code"].to_s.strip
        return nil unless code.match?(REMEDIATION_CODE_PATTERN)

        remediated_on = parse_optional_date(remediation["remediated_on"])
        return nil unless remediated_on && remediated_on <= @as_of

        {
          "remediation_code" => code,
          "remediated_on" => remediated_on.iso8601
        }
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
