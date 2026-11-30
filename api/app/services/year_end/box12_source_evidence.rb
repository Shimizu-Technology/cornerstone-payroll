# frozen_string_literal: true

require "digest"

module YearEnd
  # Canonical source-evidence digests and label matchers for reporting-only
  # Box 12 TP (cash tips) and TT (qualified overtime) classifications.
  #
  # Every reviewed classification stores the digest of the source fields
  # present at review time (including active corrective supplementals for a
  # native payroll item lineage and the current applied bridge balance for an
  # imported historical paycheck). If any underlying source amount, hours,
  # breakdown, corrective lineage, or applied bridge changes later, the stored
  # digest stops matching and the review is invalidated until re-confirmed.
  module Box12SourceEvidence
    # Maps historical source earnings/hours labels to Box 12 TT review
    # candidates so they enter the review queue. Never computes TT from a label
    # or multiplier alone — the review requires FLSA workweek evidence.
    #
    # Matches overtime, standalone OT / O/T (including numbered aliases like
    # "Overtime 2" or "OT2"), double-time aliases ("Double Time", "Double-Time",
    # "Doubletime", standalone "DT"), multiplier labels ("1.5x", "2x", "2.0x",
    # "Time and a Half", "Half-Time"), and premium / differential / callback /
    # holiday-worked earnings labels without matching unrelated labels like
    # "Other", "Total", "Subtotal", "PTO", "Regular", "Audit", or benefit
    # insurance premiums.
    HISTORICAL_OVERTIME_CANDIDATE_LABEL = /
      overtime(?:\s*\d+(?:\.\d+)?)?
      | (?<![A-Za-z])o\/t(?![A-Za-z])
      | (?<![A-Za-z])ot(?:\s*[\d.]+)?(?![A-Za-z])
      | double[\s-]?time
      | (?<![A-Za-z])dt(?:\s*[\d.]+)?(?![A-Za-z])
      | (?<![A-Za-z0-9])(?:1\.5|2(?:\.0)?)x(?![A-Za-z0-9])
      | time\s*(?:and|&)\s*a\s*half
      | half[\s-]?time
      | (?<!insurance\s)(?<!health\s)(?<!medical\s)(?<!dental\s)(?<!vision\s)\bpremium\b
      | \b(?:shift|night|weekend|holiday)\s+(?:diff(?:erential)?|worked)\b
      | \bcall[\s-]?back\b
    /ix
    HISTORICAL_OVERTIME_LABEL = HISTORICAL_OVERTIME_CANDIDATE_LABEL

    PAYROLL_ITEM_FIELDS = %w[
      id pay_period_id correction_for_payroll_item_id gross_pay pay_rate hours_worked
      overtime_hours tips reported_tips cash_tips_reported service_charge_wages
      social_security_taxable_tips qualified_overtime_compensation
    ].freeze

    module_function

    def overtime_label?(label)
      label.to_s.match?(HISTORICAL_OVERTIME_CANDIDATE_LABEL)
    end

    def for_source(source_scope, record, supplementals: nil, balance: nil)
      case source_scope.to_s
      when "payroll_item" then for_payroll_item(record, supplementals: supplementals)
      when "historical_paycheck" then for_historical_paycheck(record, balance: balance)
      when "historical_balance" then for_historical_balance(record)
      else
        raise ArgumentError, "Unsupported Box 12 classification source scope: #{source_scope}"
      end
    end

    def for_payroll_item(item, supplementals: nil)
      active_supplementals = if supplementals.nil?
        active_supplementals_for_payroll_item(item)
      else
        Array(supplementals).sort_by(&:id)
      end

      payload = {
        scope: "payroll_item",
        fields: payroll_item_field_snapshot(item),
        supplementals: active_supplementals.map do |supp|
          {
            fields: payroll_item_field_snapshot(supp),
            input_adjustments: QuickbooksHistory::CanonicalJson.normalize(
              supp.calculation_context_snapshot.to_h.dig("corrective_paycheck", "input_adjustments")
            )
          }
        end
      }
      digest(payload)
    end

    def for_historical_paycheck(check, balance: nil)
      applied_balance = balance.nil? ? latest_applied_balance_for_paycheck(check) : balance
      payload = {
        scope: "historical_paycheck",
        id: check.id,
        historical_import_batch_id: check.historical_import_batch_id,
        employee_id: check.employee_id,
        pay_date: check.pay_date&.iso8601,
        gross_pay: normalize_value(check.gross_pay),
        earnings_breakdown: QuickbooksHistory::CanonicalJson.normalize(check.earnings_breakdown),
        hours_breakdown: QuickbooksHistory::CanonicalJson.normalize(check.hours_breakdown),
        applied_bridge_balance_id: applied_balance&.id,
        applied_bridge_id: applied_balance&.historical_ytd_bridge_id,
        applied_bridge_balance_digest: applied_balance ? for_historical_balance(applied_balance) : nil
      }
      digest(payload)
    end

    def for_historical_balance(balance)
      payload = {
        scope: "historical_balance",
        id: balance.id,
        historical_ytd_bridge_id: balance.historical_ytd_bridge_id,
        employee_id: balance.employee_id,
        tax_year: balance.tax_year,
        through_pay_date: balance.through_pay_date&.iso8601,
        gross_pay: normalize_value(balance.gross_pay),
        reported_tips: normalize_value(balance.reported_tips),
        social_security_taxable_tips: normalize_value(balance.social_security_taxable_tips),
        source_breakdown: QuickbooksHistory::CanonicalJson.normalize(balance.source_breakdown)
      }
      digest(payload)
    end

    def active_supplementals_for_payroll_item(item)
      return [] if item.correction_for_payroll_item_id.present? || item.pay_period&.pay_date.nil?

      year = item.pay_period.pay_date.year
      YearEnd::W2PayrollItems.scope(item.company_id, year)
        .where(employee_id: item.employee_id, correction_for_payroll_item_id: item.id)
        .order(:id)
        .to_a
    end

    def latest_applied_balance_for_paycheck(check)
      return nil unless check&.pay_date && check.historical_import_batch_id && check.employee_id

      bridge = HistoricalImportBatch.where(id: check.historical_import_batch_id, company_id: check.company_id)
        .includes(:latest_applied_historical_ytd_bridge)
        .first&.latest_applied_historical_ytd_bridge
      return nil unless bridge

      HistoricalEmployeeYtdBalance.find_by(
        company_id: check.company_id,
        historical_ytd_bridge_id: bridge.id,
        employee_id: check.employee_id,
        tax_year: check.pay_date.year
      )
    end

    def payroll_item_field_snapshot(item)
      PAYROLL_ITEM_FIELDS.to_h { |field| [ field, normalize_value(item.public_send(field)) ] }
    end

    def historical_paycheck_is_opening_summary?(check)
      check.reconciliation_status == "opening_summary" ||
        check.historical_pay_period&.period_type == "opening_summary"
    end

    def historical_balance_overtime?(balance)
      historical_balance_overtime_labels(balance).any?
    end

    def historical_balance_overtime_labels(balance)
      earnings = balance.source_breakdown.to_h["earnings_breakdown"]
      return [] unless earnings.is_a?(Hash)

      earnings.filter_map do |label, amount|
        label.to_s if overtime_label?(label) && decimal(amount).nonzero?
      end.sort
    end

    def historical_balance_overtime_earnings(balance)
      earnings = balance.source_breakdown.to_h["earnings_breakdown"]
      return 0.to_d unless earnings.is_a?(Hash)

      earnings.sum(0.to_d) do |label, amount|
        overtime_label?(label) ? decimal(amount) : 0.to_d
      end.round(2)
    end

    def historical_paycheck_tips(check)
      Array(check.earnings_breakdown).sum(0.to_d) do |entry|
        hash = entry.to_h
        label = hash["label"] || hash[:label]
        amount = hash["amount"] || hash[:amount]
        label.to_s.match?(QuickbooksHistory::YtdBridgePlan::TIPS) ? decimal(amount) : 0.to_d
      end.round(2)
    end

    def historical_paycheck_overtime_earnings(check)
      Array(check.earnings_breakdown).sum(0.to_d) do |entry|
        hash = entry.to_h
        label = hash["label"] || hash[:label]
        amount = hash["amount"] || hash[:amount]
        overtime_label?(label) ? decimal(amount) : 0.to_d
      end.round(2)
    end

    def historical_paycheck_overtime_hours(check)
      Array(check.hours_breakdown).sum(0.to_d) do |entry|
        hash = entry.to_h
        label = hash["label"] || hash[:label]
        hours = hash["hours"] || hash[:hours] || hash["amount"] || hash[:amount]
        overtime_label?(label) ? decimal(hours) : 0.to_d
      end.round(4)
    end

    def historical_paycheck_overtime_labels(check)
      labels = []
      Array(check.earnings_breakdown).each do |entry|
        hash = entry.to_h
        label = (hash["label"] || hash[:label]).to_s
        amount = hash["amount"] || hash[:amount]
        labels << label if overtime_label?(label) && decimal(amount).nonzero?
      end
      Array(check.hours_breakdown).each do |entry|
        hash = entry.to_h
        label = (hash["label"] || hash[:label]).to_s
        hours = hash["hours"] || hash[:hours] || hash["amount"] || hash[:amount]
        labels << label if overtime_label?(label) && decimal(hours).nonzero?
      end
      labels.uniq.sort
    end

    def historical_paycheck_has_tips?(check)
      !historical_paycheck_tips(check).zero?
    end

    def historical_paycheck_has_overtime?(check)
      !historical_paycheck_overtime_earnings(check).zero? || !historical_paycheck_overtime_hours(check).zero?
    end

    def decimal(value)
      BigDecimal(value.to_s, exception: false) || 0.to_d
    end

    def normalize_value(value)
      case value
      when nil then nil
      when Integer then value
      when Numeric then BigDecimal(value.to_s).round(4).to_s("F")
      when Date then value.iso8601
      else value.to_s
      end
    end

    def digest(payload)
      Digest::SHA256.hexdigest(JSON.generate(QuickbooksHistory::CanonicalJson.normalize(payload)))
    end
  end
end
