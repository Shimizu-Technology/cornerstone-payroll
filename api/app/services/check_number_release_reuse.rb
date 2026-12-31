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
      payroll_item_id: candidates.map(&:financial_correction_origin_item_id)).order(:id).index_by(&:payroll_item_id)
    return {} if releases.empty?

    numbers = releases.values.map(&:check_number)
    conflicts = pay_period.company.check_number_conflicts(numbers)
    other_checks = CheckNumberRelease::OtherCheckHistory.new(pay_period.company_id, numbers)
    used = Set.new
    candidates.each_with_object({}) do |item, plan|
      release = releases[item.financial_correction_origin_item_id]
      next unless release

      number = release.check_number
      next if conflicts.key?(number) ||
        other_checks.used_by_another_check?(number, payroll_item_id: release.payroll_item_id, since: release.created_at) ||
        !used.add?(CheckNumberIdentity.normalize(number))

      plan[item.id] = number
    end
  end
end
