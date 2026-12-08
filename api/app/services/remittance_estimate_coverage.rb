# frozen_string_literal: true

class RemittanceEstimateCoverage
  def initialize(company:, recent_since:, recent_through: nil)
    @company = company
    @window = recent_since..recent_through
  end

  def call
    { coverage: counts, uncovered_deductions: uncovered_deductions(period_items) }
  end

  def counts
    postings = PayrollLiabilityPosting.where(company: @company, pay_period_id: periods.select(:id))
    sources = postings.source_postings.pluck(:pay_period_id, :id).group_by(&:first)
    reversed = postings.reversals.pluck(:source_posting_id).to_set
    items_by_period = period_items.group_by(&:pay_period_id)
    counts = { total: 0, covered: 0, reversed_only: 0, no_liability_expected: 0, missing: 0 }

    periods.ids.each do |period_id|
      period_sources = sources.fetch(period_id, [])
      bucket = if period_sources.any? { |_, id| !reversed.include?(id) }
        :covered
      elsif period_sources.any?
        :reversed_only
      elsif items_by_period.fetch(period_id, []).any? { |item| liability_expected?(item) }
        :missing
      else
        :no_liability_expected
      end
      counts[:total] += 1
      counts[bucket] += 1
    end

    counts
  end

  private

  def period_items
    @period_items ||= PayrollItem.where(company: @company,
      pay_period_id: periods.select(:id))
      .financially_reportable.includes(:payroll_item_field_entries, payroll_item_deductions: :deduction_type)
  end

  def periods
    @company.pay_periods.reportable_committed.where(pay_date: @window)
  end

  def liability_expected?(item)
    PayrollLiabilityPostingService::CORE_COMPONENTS.values.any? { |field, _, _| item.public_send(field).to_d.nonzero? } ||
      item.payroll_item_field_entries.any? do |entry|
        entry.active? && entry.amount.to_d.nonzero? && (entry.employer_contribution? || mapped_field?(entry))
      end ||
      item.payroll_item_deductions.any? do |deduction|
        deduction.amount.to_d.nonzero? && (deduction.employer_contribution? || mapped_deduction?(deduction))
      end
  end

  def uncovered_deductions(items)
    by_label = Hash.new { |labels, label| labels[label] = Hash.new(0.to_d) }
    items.each do |item|
      item.payroll_item_field_entries.each do |entry|
        next unless entry.active? && entry.kind == "deduction" && !mapped_field?(entry)
        next if QuickbooksPayrollReportData.overridden_loan_field_entry?(item, entry)

        by_label[entry.label][item.pay_period_id] += entry.amount.to_d
      end
      item.payroll_item_deductions.each do |deduction|
        next if deduction.employer_contribution? || mapped_deduction?(deduction) || deduction.amount.to_d.zero?
        next if PayrollComponentMirrors.field_for(item, deduction)

        by_label[deduction.label][item.pay_period_id] += deduction.amount.to_d
      end
    end
    by_label.sort.filter_map do |label, by_period|
      amounts = by_period.values.reject(&:zero?)
      { label:, amount: amounts.sum.round(2).to_f, period_count: amounts.size } if amounts.any?
    end
  end

  def mapped_field?(entry)
    entry.kind == "deduction" && PayrollLiabilityPostingService::FIELD_CATEGORY_MAP.key?(entry.category)
  end

  def mapped_deduction?(deduction)
    deduction.deduction_type&.sub_category.in?(%w[retirement garnishment child_support benefit])
  end
end
