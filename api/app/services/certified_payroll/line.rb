# frozen_string_literal: true

require "digest"

module CertifiedPayroll
  # One computed certified line, before it is saved as a
  # PayrollItemCertifiedLine (docs/certified-payroll/CALCULATION_DESIGN.md
  # §1.2, §3.1). Approve and commit compare a fresh build with the saved row on
  # the canonical payload (§3.5), which is also what the paycheck's
  # calculation record digests.
  class Line < Struct.new(
    :company_id, :pay_period_id, :employee_id, :company_module_switch_id, :time_entry_id,
    :project_id, :classification_id, :employee_wage_rate_id, :project_code, :classification_code, :classification_name,
    :work_date, :workweek_started_on, :started_at, :sequence_in_day, :line_index,
    :hours_worked, :regular_hours, :overtime_hours, :rule_set_versions, :regime_floors, :binding_regime_keys,
    :employee_base_rate, :applied_basic_rate, :actual_plan_fringe_credit, :applied_wd_fringe_credit, :applied_cash_fringe_rate,
    :h2b_ccpwr_floor_rate, :parity_floor_rate, :ot_basic_rate, :ot_premium_rate,
    :st_basic_amount, :cash_fringe_amount, :ot_premium_amount,
    :overtime_method, :weighted_ot_floor_mode, :excess_cash_fringe_ot_treatment, :ccpwr_offsets_fringe,
    :ot_agreement_id, :ot_agreement_facts,
    :is_apprentice, :apprentice_ratio_override_to_journeyworker, :apprentice_level, :trace,
    keyword_init: true
  )
    HOUR_FIELDS = %i[hours_worked regular_hours overtime_hours].freeze
    RATE_FIELDS = %i[
      employee_base_rate applied_basic_rate actual_plan_fringe_credit applied_wd_fringe_credit applied_cash_fringe_rate
      h2b_ccpwr_floor_rate parity_floor_rate ot_basic_rate ot_premium_rate
    ].freeze
    AMOUNT_FIELDS = %i[st_basic_amount cash_fringe_amount ot_premium_amount].freeze
    PLAIN_FIELDS = %i[
      line_index time_entry_id employee_id pay_period_id sequence_in_day project_id project_code classification_id
      classification_code classification_name employee_wage_rate_id company_module_switch_id
      overtime_method weighted_ot_floor_mode excess_cash_fringe_ot_treatment ccpwr_offsets_fringe ot_agreement_id
      is_apprentice apprentice_ratio_override_to_journeyworker apprentice_level
    ].freeze
    # The fields G2 and F1(a) compare, and the paycheck's digest covers (§3.5).
    # ot_agreement_facts: the overtime agreement's dates and document as the
    # calculation read them (§11.4), so a changed agreement makes the line stale.
    COMPARED = (PLAIN_FIELDS + %i[work_date workweek_started_on started_at] + HOUR_FIELDS + RATE_FIELDS + AMOUNT_FIELDS +
      %i[rule_set_versions regime_floors binding_regime_keys ot_agreement_facts]).freeze
    FLOOR_DECIMALS = %w[base fringe cash_fringe_required].freeze

    def self.from_record(record)
      new(**members.index_with { |member| record.public_send(member) })
    end

    # A RateResolver::Floor as the line stores it: string keys, decimals as
    # four-decimal strings, so the saved JSON is already canonical.
    def self.floor_payload(floor)
      floor.to_h.transform_keys(&:to_s).to_h do |key, value|
        [ key, FLOOR_DECIMALS.include?(key) ? decimal4(value) : value ]
      end.sort.to_h
    end

    def self.decimal4(value)
      value.nil? ? nil : format("%.4f", BigDecimal(value.to_s))
    end

    def self.decimal2(value)
      value.nil? ? nil : format("%.2f", BigDecimal(value.to_s))
    end

    # SHA-256 of the canonical payload of lines in line_index order.
    def self.digest(lines)
      Digest::SHA256.hexdigest(JSON.generate(lines.sort_by(&:line_index).map(&:canonical)))
    end

    def canonical
      payload = PLAIN_FIELDS.index_with { |field| public_send(field) }
      payload[:work_date] = work_date&.to_date&.iso8601
      payload[:workweek_started_on] = workweek_started_on&.to_date&.iso8601
      payload[:started_at] = started_at&.utc&.iso8601(6)
      HOUR_FIELDS.each { |field| payload[field] = self.class.decimal4(public_send(field)) }
      RATE_FIELDS.each { |field| payload[field] = self.class.decimal4(public_send(field)) }
      AMOUNT_FIELDS.each { |field| payload[field] = self.class.decimal2(public_send(field)) }
      payload[:rule_set_versions] = rule_set_versions.to_h.transform_keys(&:to_s).sort.to_h
      payload[:regime_floors] = Array(regime_floors).map do |floor|
        floor.to_h.transform_keys(&:to_s).to_h do |key, value|
          [ key, FLOOR_DECIMALS.include?(key) ? self.class.decimal4(value) : value ]
        end.sort.to_h
      end
      payload[:binding_regime_keys] = Array(binding_regime_keys).map(&:to_s).sort
      payload[:ot_agreement_facts] = ot_agreement_facts&.to_h&.transform_keys(&:to_s)&.sort&.to_h
      payload.transform_keys(&:to_s).sort.to_h
    end

    def covered?
      project_id.present?
    end

    def record_attributes
      to_h
    end
  end
end
