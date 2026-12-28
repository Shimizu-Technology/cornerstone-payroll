# frozen_string_literal: true

# A package can still have been downloaded or printed after its preparation
# status expires. Look at the immutable manifests, without testing their age.
module CheckExposureHistory
  def self.packaged_numbers(company_id:, checks:)
    numbers = checks.filter_map(&:check_number).uniq
    return Set.new if numbers.empty?

    CheckPrintRun.where(company_id:)
      .joins("CROSS JOIN LATERAL jsonb_array_elements(check_print_runs.manifest) AS entry")
      .where("entry ->> 'check_number' IN (?)", numbers)
      .distinct.pluck(Arel.sql("entry ->> 'check_number'")).to_set
  end

  def self.paycheck_recorded?(item, packaged_numbers:)
    packaged_numbers.include?(item.check_number) || item.check_printed_at.present? || item.check_prepared_at.present? ||
      item.check_events.any? do |event|
        event.check_number == item.check_number && PayrollPaymentMethodEligibility::ACTIVITY_EVENTS.include?(event.event_type)
      end
  end
end
