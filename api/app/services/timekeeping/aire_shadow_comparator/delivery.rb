# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    class Delivery
      def initialize(report)
        @report = report
        @counts = { paper_checks: 0, direct_deposits: 0, voided: 0, replacements: 0 }
        @numbers = Set.new
        @issued = 0.to_d
        @due = 0.to_d
        @expected = { paper_checks: 0, direct_deposits: 0 }
      end

      def add(worker, item, net)
        events = item.check_events
        evidence = EmployeePayrollPaymentEvidence.new(item).call
        method = item.effective_payment_delivery_method
        raise Refused unless %w[paper_check direct_deposit].include?(method)

        paper = method == "paper_check"
        voids = events.count { |event| event.event_type == "voided" }
        replacements = events.count { |event| event.event_type == "replaced" }
        @counts[:voided] += [ voids, item.voided? ? 1 : 0 ].max
        @counts[:replacements] += replacements
        due = net || item.net_pay
        expected_method = item.calculation_context_snapshot["item_payment_delivery_method"] || method
        channel = expected_method == "paper_check" ? :paper_checks : :direct_deposits
        if due.positive?
          @due += due
          @expected[channel] += 1
        end
        issued = evidence[:status] == "issued" && item.payroll_included? && item.net_pay.positive? &&
          (paper ? current_check?(item) : item.direct_deposit_payment_confirmation.historical_evidence_valid?)
        if issued
          @issued += item.net_pay
          @counts[paper ? :paper_checks : :direct_deposits] += 1
        end
        timely = issued && evidence[:effective_on] && evidence[:effective_on] <= item.pay_period.pay_date
        valid = method == expected_method && (due.positive? ? timely : due.zero? && !issued && item.net_pay.zero?)
        @report.record(worker, "delivery", valid, method: method, status: evidence[:status],
          effective_on: evidence[:effective_on]&.iso8601, replacements: replacements, voids: voids)
      end

      def finish
        @report.compare(nil, "delivery_totals", @expected.merge(net: @due),
          @counts.slice(:paper_checks, :direct_deposits).merge(net: @issued))
        @counts.merge(issued_net: currency(@issued), expected_net: currency(@due))
      end

      private

      def currency(amount)
        whole, fraction = amount.to_s("F").split(".")
        "#{whole}.#{fraction.ljust(2, '0')}"
      end

      def current_check?(item)
        return false unless item.check_number.present? && @numbers.add?(item.check_number)

        events = item.check_events.select { |event| event.check_number == item.check_number }
        deliveries = events.select { |event| event.event_type == "delivered" }
        return false unless deliveries.one? && events.none? { |event| event.event_type == "voided" }

        delivery = deliveries.sole
        replacement = events.select { |event| event.event_type == "replaced" }.max_by(&:id)
        return false if replacement && replacement.id > delivery.id
        if item.replaced_check_number.present?
          return false unless replacement && item.check_events.any? do |event|
            event.event_type == "voided" && event.check_number == item.replaced_check_number && event.id < replacement.id
          end
        end

        delivery.company_id == item.company_id && delivery.historical_delivery_evidence_valid?
      end
    end
  end
end
