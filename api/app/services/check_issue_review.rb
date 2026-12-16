# frozen_string_literal: true

require "digest"

# What a person reviews before recording paychecks as issued, and the
# fingerprint that binds "I released this check" to that exact instrument.
#
# The fingerprint covers the check's number, amount, legal payee and mailing
# address, its rendered inputs (the rendering fingerprint a saved package
# seals: words, memo, date, stub) and its issuance identity, the latest
# event that assigned, reissued, replaced, renumbered or voided this
# instrument. The page shows what the fingerprint covers and sends it back;
# a delivery recomputes it under the row lock and refuses any difference.
#
# One review is built per request. It loads the rendering dependencies,
# instrument and delivery events, retired numbers and prepared packages for
# every check at once, and renders each check's inputs once, shared by the
# fingerprint and the package-currency check. A delivery builds it after
# taking the row locks, so what it read can't change underneath.
#
# Rendering is most of the cost, so a batch renders its checks before taking
# the locks (#render_all) and the locked review reuses each check's rendered
# inputs only when its render version is unchanged under the locks: every
# row it renders from (paycheck, earnings, deductions, field entries, loan
# lines, payee, department, company, pay period), and the company's runs,
# paychecks, loans, carried-in balances and history decisions that feed
# year-to-date stub lines. Any other check is rendered again under the locks.
class CheckIssueReview
  INSTRUMENT_EVENTS = %w[assigned reprinted replaced renumbered voided].freeze
  RENDER_PRELOADS = [
    :payroll_item_earnings, :payroll_item_field_entries, :company,
    { payroll_item_deductions: :deduction_type, employee: :department, pay_period: :company, loan_schedule_lines: :employee_loan }
  ].freeze

  # prerendered: a review of the same checks built before the locks.
  def initialize(items, prerendered: nil)
    @items = Array(items)
    ActiveRecord::Associations::Preloader.new(records: @items, associations: RENDER_PRELOADS).call
    ids = @items.map(&:id)
    @instrument_event_ids = CheckEvent.where(payroll_item_id: ids, event_type: INSTRUMENT_EVENTS).group(:payroll_item_id).maximum(:id)
    @deliveries = CheckEvent.where(payroll_item_id: ids, event_type: "delivered").order(:id).group_by(&:payroll_item_id)
    @retired_numbers = @items.group_by(&:company_id).transform_values do |company_items|
      company_items.first.company.retired_check_numbers(company_items.map(&:check_number))
    end
    @prepared_runs = CheckPrintRun.where(pay_period_id: @items.map(&:pay_period_id).uniq, status: "prepared")
      .includes(:company, :pay_period).order(generated_at: :desc, id: :desc).group_by(&:pay_period_id)
    @render_digests = {}
    reuse_render_digests(prerendered) if prerendered
  end

  # Renders every check's inputs now (before a batch takes its locks).
  def render_all
    @items.each { |item| fingerprint(item) }
    self
  end

  # payroll_item id => a digest of what its rendered inputs depend on: every
  # preloaded row it renders from, and the company-wide watermark.
  def render_versions
    @render_versions ||= begin
      watermark = render_watermark
      @items.to_h do |item|
        rows = [ item, item.employee, item.employee&.department, item.company, item.pay_period,
                 *item.payroll_item_earnings, *item.payroll_item_field_entries,
                 *item.payroll_item_deductions.flat_map { |deduction| [ deduction, deduction.deduction_type ] },
                 *item.loan_schedule_lines.flat_map { |line| [ line, line.employee_loan ] } ]
        [ item.id, Digest::SHA256.hexdigest(JSON.generate([ rows.map { |row| row&.attributes }, watermark ])) ]
      end
    end
  end

  # The legal payee and mailing address are bound here directly, whatever
  # the check stock prints (First Hawaiian four-up stock prints no address),
  # because what was reviewed is what is attested.
  def fingerprint(item)
    company = item.company
    employee = item.employee
    Digest::SHA256.hexdigest(JSON.generate([
      "payroll_item", item.id, item.check_number.to_s, item.net_pay.to_d.to_s("F"),
      employee&.legal_name.to_s, employee&.full_address.to_s,
      CheckPrintRenderFingerprint.for_record(item, company: company, check_stock_type: company.check_stock_type, cache: @render_digests),
      @instrument_event_ids[item.id]
    ]))
  end

  # The fields the page shows, with the fingerprint it sends back.
  def row(item)
    employee = item.employee
    {
      payroll_item_id: item.id,
      check_number: item.check_number,
      net_pay: item.net_pay.to_d.to_s("F"),
      payee: employee&.legal_name,
      payee_address: employee&.full_address.to_s.presence,
      # The date printed on the check; an issue date in another year needs confirming.
      check_date: (item.check_date || item.pay_period.pay_date)&.iso8601,
      fingerprint: fingerprint(item)
    }
  end

  # This check number belongs to a voided or replaced instrument.
  def retired?(item)
    @retired_numbers.fetch(item.company_id).include?(CheckNumberIdentity.normalize(item.check_number))
  end

  # The delivery already recorded for this check's current number, if any.
  def delivery_for(item)
    Array(@deliveries[item.id]).find { |event| event.check_number == item.check_number }
  end

  # Whether a saved, prepared package still matches this check.
  def package_current?(item)
    CheckPackagePreparation.new(item, runs: @prepared_runs.fetch(item.pay_period_id, []), cache: @render_digests).current?
  end

  protected

  def render_digests_for(item_ids)
    @render_digests.select { |(record_class, record_id), _digest| record_class == "PayrollItem" && item_ids.include?(record_id) }
  end

  private

  def reuse_render_digests(prerendered)
    before = prerendered.render_versions
    unchanged = render_versions.select { |id, version| before[id] == version }.keys.to_set
    @render_digests.merge!(prerendered.render_digests_for(unchanged))
  end

  # Company-wide inputs of year-to-date stub lines: every run and paycheck
  # (status, void, reversal), the payees' loans, carried-in balances and
  # bridge-overlap decisions.
  def render_watermark
    company_ids = @items.map(&:company_id).uniq
    employee_ids = @items.map(&:employee_id).uniq
    stamp = [ Arel.sql("MAX(updated_at)"), Arel.sql("COUNT(*)") ]
    [ PayPeriod.where(company_id: company_ids).pick(*stamp),
      PayrollItem.where(company_id: company_ids).pick(*stamp),
      EmployeeLoan.where(employee_id: employee_ids).pick(*stamp),
      HistoricalEmployeeYtdBalance.where(employee_id: employee_ids).pick(*stamp),
      HistoricalYtdBridge.where(company_id: company_ids).pick(*stamp),
      # Append-only: a new decision is a new row.
      PayrollBridgeOverlapDecision.where(company_id: company_ids).pick(Arel.sql("MAX(id)"), Arel.sql("COUNT(*)")) ]
  end
end
