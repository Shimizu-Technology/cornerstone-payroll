# frozen_string_literal: true

module CheckNumberReleaseHistory
  CONFIRMATION = "This check was never printed or handed out"

  def self.releases
    CheckEvent.where(event_type: "number_released")
  end

  def self.unreleased_voids(company_id)
    CheckEvent.where(company_id:, event_type: "voided").where(<<~SQL.squish, company_id)
      NOT EXISTS (
        SELECT 1 FROM check_events AS release
        WHERE release.company_id = ?
          AND release.payroll_item_id = check_events.payroll_item_id
          AND release.event_type = 'number_released'
          AND release.details ->> 'void_event_id' = check_events.id::text
          AND release.check_number IS NOT DISTINCT FROM check_events.check_number
      )
    SQL
  end

  def self.packages_for(item)
    CheckPrintRun.where(company_id: item.company_id, pay_period_id: item.pay_period_id)
      .where("manifest @> ?", [ { source_type: "payroll_item", source_id: item.id } ].to_json)
  end

  def self.with_check_history(scope)
    scope.with_check_number.or(scope.where(id: releases.select(:payroll_item_id)))
  end

  def self.for_items(items, company_id:)
    released = items.filter_map do |item|
      event = item.check_events.select { |entry| entry.event_type == "number_released" }.max_by(&:id)
      [ item.id, event.check_number ] if event
    end
    return {} if released.empty?

    numbers = released.map(&:last)
    paychecks = CheckNumberIdentity.matching(
      PayrollItem.where(company_id:).not_voided.financially_reportable, :check_number, numbers
    ).pluck(:check_number, :pay_period_id, :id)
    payments = CheckNumberIdentity.matching(
      NonEmployeeCheck.where(company_id:, voided: false, payment_method: "check"), :check_number, numbers
    ).pluck(:check_number, :id)
    links = paychecks.to_h do |number, pay_period_id, id|
      [ CheckNumberIdentity.normalize(number), "/companies/#{company_id}/pay-runs/#{pay_period_id}/checks?check=#{id}" ]
    end
    payments.each do |number, id|
      links[CheckNumberIdentity.normalize(number)] ||= "/checks-payments?tab=payments&payment=#{id}"
    end

    released.to_h do |id, number|
      [ id, { number: number, reused_path: links[CheckNumberIdentity.normalize(number)] } ]
    end
  end
end
