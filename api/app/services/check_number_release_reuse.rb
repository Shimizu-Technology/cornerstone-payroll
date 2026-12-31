# frozen_string_literal: true

module CheckNumberReleaseReuse
  def self.plan(pay_period, items)
    return {} unless pay_period.correction_run?

    candidates = items.select do |item|
      item.financial_correction_origin_item_id && item.check_number.nil? && item.net_pay.to_d.positive? &&
        item.effective_payment_delivery_method == "paper_check"
    end
    return {} if candidates.empty?

    releases = CheckNumberReleaseHistory.releases.where(company_id: pay_period.company_id,
      payroll_item_id: candidates.map(&:financial_correction_origin_item_id)).order(:id)
    numbers = releases.pluck(:payroll_item_id, :check_number).to_h
    conflicts = pay_period.company.check_number_conflicts(numbers.values)
    used = Set.new
    candidates.each_with_object({}) do |item, plan|
      number = numbers[item.financial_correction_origin_item_id]
      next if !number || conflicts.key?(number) || !used.add?(CheckNumberIdentity.normalize(number))

      plan[item.id] = number
    end
  end
end
