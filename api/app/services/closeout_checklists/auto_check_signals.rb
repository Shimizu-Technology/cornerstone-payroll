# frozen_string_literal: true

module CloseoutChecklists
  # Read-only status hints for run checklist items, evaluated when the
  # checklist is read. A hint only tells the operator what the records show;
  # it never completes an item and never blocks completing one by hand.
  class AutoCheckSignals
    HINTS = {
      "eftps_recorded" => {
        "met" => "An EFTPS payment to the United States Treasury is recorded for this pay run.",
        "not_met" => "No EFTPS payment to the United States Treasury is recorded for this pay run yet."
      },
      "guam_withholding_recorded" => {
        "met" => "A Guam income tax withholding payment is recorded for this pay run.",
        "not_met" => "No Guam income tax withholding payment is recorded for this pay run yet."
      }
    }.freeze

    def initialize(pay_period)
      @pay_period = pay_period
      @results = {}
    end

    # { "signal_status" => "not_applicable" | "met" | "not_met", "signal_hint" => String | nil }
    def evaluate(signal)
      return { "signal_status" => "not_applicable", "signal_hint" => nil } if signal.blank? || signal == "none"

      status = (@results[signal] ||= recorded?(signal) ? "met" : "not_met")
      { "signal_status" => status, "signal_hint" => HINTS.dig(signal, status) }
    end

    private

    def recorded?(signal)
      line = { pay_period_id: @pay_period.id }
      scope = RemittanceSettlement.current.where(company_id: @pay_period.company_id)
      case signal
      when "eftps_recorded"
        scope = scope.where(authority: PayrollLiabilityPostingService::US_TREASURY, method: "eftps")
      when "guam_withholding_recorded"
        scope = scope.where(authority: PayrollLiabilityPostingService::GUAM_DRT)
        line[:category] = RemittanceSettlements::FitCheckStatus::FIT_CATEGORY
      else
        return false
      end
      scope.where("intended_allocation @> ?::jsonb", [ line ].to_json).exists?
    end
  end
end
