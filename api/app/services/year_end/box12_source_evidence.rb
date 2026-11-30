# frozen_string_literal: true

require "digest"

module YearEnd
  # Canonical source-evidence digests and label matchers for reporting-only
  # Box 12 TP (cash tips) and TT (qualified overtime) classifications.
  #
  # Every reviewed classification stores the digest of the source fields
  # present at review time. If any underlying source amount, hours, or
  # breakdown changes later, the stored digest stops matching and the review
  # is invalidated until re-confirmed.
  module Box12SourceEvidence
    # Matches "Overtime", "Overtime Pay", standalone "OT", "Gross pay - OT",
    # "OT_1.5x", etc., without matching unrelated words like "Other", "Total",
    # "Subtotal", or "PTO".
    HISTORICAL_OVERTIME_LABEL = /overtime|(?<![A-Za-z])ot(?![A-Za-z])/i

    PAYROLL_ITEM_FIELDS = %w[
      id pay_period_id gross_pay pay_rate hours_worked overtime_hours
      tips reported_tips cash_tips_reported social_security_taxable_tips
      qualified_overtime_compensation
    ].freeze

    module_function

    def overtime_label?(label)
      label.to_s.match?(HISTORICAL_OVERTIME_LABEL)
    end

    def for_source(source_scope, record)
      case source_scope.to_s
      when "payroll_item" then for_payroll_item(record)
      when "historical_paycheck" then for_historical_paycheck(record)
      when "historical_balance" then for_historical_balance(record)
      else
        raise ArgumentError, "Unsupported Box 12 classification source scope: #{source_scope}"
      end
    end

    def for_payroll_item(item)
      payload = {
        scope: "payroll_item",
        fields: PAYROLL_ITEM_FIELDS.to_h { |field| [ field, normalize_value(item.public_send(field)) ] }
      }
      digest(payload)
    end

    def for_historical_paycheck(check)
      payload = {
        scope: "historical_paycheck",
        id: check.id,
        historical_import_batch_id: check.historical_import_batch_id,
        employee_id: check.employee_id,
        pay_date: check.pay_date&.iso8601,
        gross_pay: normalize_value(check.gross_pay),
        earnings_breakdown: QuickbooksHistory::CanonicalJson.normalize(check.earnings_breakdown),
        hours_breakdown: QuickbooksHistory::CanonicalJson.normalize(check.hours_breakdown)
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
        source_breakdown: QuickbooksHistory::CanonicalJson.normalize(balance.source_breakdown)
      }
      digest(payload)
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

    def historical_paycheck_has_tips?(check)
      historical_paycheck_tips(check).nonzero?
    end

    def historical_paycheck_has_overtime?(check)
      historical_paycheck_overtime_earnings(check).nonzero? || historical_paycheck_overtime_hours(check).nonzero?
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
