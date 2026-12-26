# frozen_string_literal: true

require "digest"

module CertifiedPayroll
  # Builds one project's weekly report snapshot from committed frozen certified
  # lines (docs/certified-payroll/BUILD_PLAN.md CP-1.5, SPEC.md §4.4, §6). It
  # only reads; CertifiedPayroll::Reports saves what it builds.
  #
  # Rows (SPEC §6 item 1): one per worker per classification per applied basic
  # rate, with journeyworker or apprentice status and level in the key
  # (CALCULATION_DESIGN.md §4.1 note). A wage determination modification that
  # takes effect mid-week and changes the rate gives two rows; one that keeps
  # the rate keeps one row and both modifications appear in the header. When a
  # row's overtime hours carry more than one premium rate (possible under
  # per_classification_wd_floor), the row splits once more by premium rate so
  # Column 6A shows one OT rate per row.
  #
  # All Work figures (29 CFR 5.5(a)(3)(i): gross wages, deductions and actual
  # wages paid) come from the paycheck that carries the worker's lines that
  # week, in full, so they equal the paycheck to the cent. A paycheck that
  # spans two workweeks shows its full figures on each week's report
  # (all_work.paycheck_covers names the dates); nothing is pro-rated.
  #
  # Supplemental corrections (CP-1.8b path 2, SPEC §6 item 5): a paycheck's
  # active supplemental corrections hold deltas, so the worker's All Work
  # figures are the original plus every active supplemental, which equals the
  # corrected paycheck. The rows (hours and project pay) come from the frozen
  # lines, which a supplemental never changes (CorrectionInputs refuses a
  # change to certified hours or rates).
  #
  # Revisions (CP-1.8b): revision is the snapshot's "revision" block (kind,
  # number, the revision it replaces and its money digest, and the label
  # corrections of RevisionLabels). Its labels are applied to the rows, and the
  # block is kept in the snapshot, so rebuilding a revision gives it again.
  #
  # The same committed data always gives the same snapshot and digest: no
  # clock time, and every list is in a fixed order.
  class ReportBuilder
    # 2 (CP-1.6 review): a worker without an SSN is identified by WorkerId, not
    # "Employee <id>"; and everything the WH-347 prints to identify the
    # report is frozen here (company address, each worker's name parts),
    # so a later edit to an employee or the company never changes a
    # report already built. Wh347Pdf refuses anything older.
    SCHEMA_VERSION = 2
    ZERO = BigDecimal("0")

    class NotReady < StandardError; end

    Result = Data.define(:snapshot, :snapshot_sha256, :pay_period_id, :source_pay_period_ids, :no_work_performed,
      :wd_references, :lines_count)

    def self.digest(value)
      Digest::SHA256.hexdigest(JSON.generate(value))
    end

    # Every figure a row prints or derives pay from, apprentice status included, so a non-money revision can't move any of them.
    MONEY_FIELDS = %w[employee_id st_hours ot_hours basic_rate ot_rate st_basic_amount ot_premium_amount fringe_credit_total
                      applied_wd_fringe_credit_total cash_in_lieu_rates cash_in_lieu_total apprentice apprentice_level
                      project_gross daily].freeze

    # The money digest of a snapshot's rows and workers, in memory or read
    # back from jsonb: both are put in canonical form first, so they agree.
    # The corrections list is provenance only: two supplementals that net to
    # zero leave the pay, and this digest, as they were.
    def self.money_digest(rows, workers)
      digest(canonical(
        "rows" => Array(rows).map { |row| row.slice(*MONEY_FIELDS) },
        "workers" => Array(workers).map do |worker|
          { "employee_id" => worker["employee_id"], "all_work" => (worker["all_work"] || {}).except("corrections") }
        end
      ))
    end

    # The digest of the frozen lines themselves (records, so no jsonb reorder).
    def self.lines_digest(lines)
      digest(lines.sort_by { |line| [ line.payroll_item_id, line.line_index ] }
        .map { |line| { "payroll_item_id" => line.payroll_item_id }.merge(Line.from_record(line).canonical) })
    end

    # A value as jsonb gives it back (JSON types: strings, numbers, booleans,
    # nil), with hash keys sorted at every depth. jsonb doesn't keep key order.
    def self.canonical(value)
      sort_keys(JSON.parse(ActiveSupport::JSON.encode(value)))
    end

    def self.sort_keys(value)
      case value
      when Hash then value.keys.sort.to_h { |key| [ key, sort_keys(value[key]) ] }
      when Array then value.map { |entry| sort_keys(entry) }
      else value
      end
    end

    def self.money(value)
      Line.decimal2(value)
    end

    def self.rate(value)
      Line.decimal4(value)
    end

    # week_end is the WH-347 frame (week_start + 6). The dates the week holds
    # are @week's (Reports::CalendarWeek): fewer for a transition week.
    # Entries and lines are found by workweek_started_on, so a transition
    # week only ever gets its own dates' work.
    # notes: the WH-347 notes (remarks) area, such as a late report's note;
    # the snapshot carries them only when there are any.
    def initialize(project:, week_starting_on:, calendar: nil, notes: [], revision: nil)
      @project = project
      @notes = notes
      @revision = revision && RevisionLabels.canonical_revision(revision)
      @company = project.company
      @week_start = week_starting_on.to_date
      @week_end = @week_start + 6
      @week = (calendar || Reports::WeekCalendar.new(@company.id)).week(@week_start)
    end

    attr_reader :week_start, :week_end

    def included_runs
      FinalGate.included_runs(@company.id)
    end

    # Pay periods that still have certified hours on this project this week
    # but aren't committed, so the week's report would be incomplete.
    def pending_runs
      open_runs = included_runs.where.not(status: "committed")
      entry_runs = CertifiedPayrollTimeEntry.where(company_id: @company.id, project_id: @project.id, workweek_started_on: @week_start,
        pay_period_id: open_runs.select(:id)).select(:pay_period_id)
      line_runs = PayrollItemCertifiedLine.where(company_id: @company.id, project_id: @project.id, workweek_started_on: @week_start,
        pay_period_id: open_runs.select(:id)).select(:pay_period_id)
      PayPeriod.where(id: entry_runs).or(PayPeriod.where(id: line_runs)).order(:start_date, :id).to_a
    end

    # Open pay periods that overlap a date the week holds: a No Work report
    # waits for them, because hours can still be entered on them. A run that
    # covers only another week's dates inside this week's 7-day frame (a
    # transition week) doesn't hold it.
    def open_runs_overlapping
      included_runs.where.not(status: "committed").where("start_date <= ? AND end_date >= ?", @week.last, @week.first)
        .order(:start_date, :id).to_a.select { |run| @week.overlaps?(run.start_date, run.end_date) }
    end

    def lines
      @lines ||= PayrollItemCertifiedLine
        .where(company_id: @company.id, project_id: @project.id, workweek_started_on: @week_start)
        .where(pay_period_id: included_runs.where(status: "committed").select(:id))
        .where(payroll_item_id: PayrollItem.where(company_id: @company.id).financially_reportable.reportable.select(:id))
        .includes(:employee, :pay_period, payroll_item: %i[pay_period payroll_item_deductions])
        .order(:payroll_item_id, :line_index).to_a
    end

    def work?
      lines.any?
    end

    # The active supplemental corrections of the paychecks the lines are on:
    # committed, not reversed, on an included run. They hold deltas, so each
    # paycheck plus its corrections is the corrected paycheck.
    def corrections
      @corrections ||= begin
        item_ids = lines.map(&:payroll_item_id).uniq
        if item_ids.empty?
          []
        else
          PayrollItem.where(company_id: @company.id, correction_for_payroll_item_id: item_ids)
            .financially_reportable.reportable
            .where(pay_period_id: included_runs.where(status: "committed").select(:id))
            .includes(:pay_period, :payroll_item_deductions).order(:id).to_a
        end
      end
    end

    # Why the week can't be reported, or nil: a certified line is frozen on a
    # supplemental correction itself, or a correction isn't the same worker's.
    # Neither is a shape the correction services write, so the report refuses
    # it rather than guess.
    def correction_problem
      corrected = lines.find { |line| line.payroll_item.correction_for_payroll_item_id.present? }
      if corrected
        return "#{corrected.employee.full_name}'s certified hours this week are on a supplemental correction paycheck, " \
          "which a report can't show. Ask support to review the correction."
      end

      originals = lines.map(&:payroll_item).index_by(&:id)
      mismatch = corrections.find { |item| item.employee_id != originals.fetch(item.correction_for_payroll_item_id).employee_id }
      return unless mismatch

      "A supplemental correction of a paycheck on this week belongs to another worker. Ask support to review the correction."
    end

    # The wage determinations in effect on a date the week holds (a No Work report's header), before any label correction.
    def references_in_effect
      wd_references_in_effect
    end

    def build!
      pending = pending_runs
      if pending.any?
        raise NotReady, "Commit #{run_names(pending)} first: #{pending.one? ? 'it has' : 'they have'} certified hours on " \
          "#{@project.code} in the week of #{LongDate.call(@week_start)}."
      end
      check_corrections!

      snapshot = work? ? work_snapshot : no_work_snapshot
      snapshot = apply_labels(snapshot, RevisionLabels.stored(@revision)) if @revision
      snapshot = snapshot.merge("notes" => @notes) if @notes.any?
      snapshot = snapshot.merge("revision" => @revision) if @revision
      runs = lines.map(&:pay_period).uniq.sort_by { |run| [ run.pay_date, run.id ] }
      # A supplemental correction's run is a source too, so the report is kept as long as the correction's pay date needs.
      sources = (runs + corrections.map(&:pay_period)).map(&:id).uniq.sort
      Result.new(snapshot: snapshot, snapshot_sha256: self.class.digest(snapshot), pay_period_id: runs.first&.id,
        source_pay_period_ids: sources, no_work_performed: !work?, wd_references: snapshot.fetch("wd_references"),
        lines_count: lines.size)
    end

    private

    def run_names(runs)
      runs.map { |run| "the #{LongDate.call(run.start_date)} to #{LongDate.call(run.end_date)} payroll" }.to_sentence
    end

    # A week is restated from the original plus its supplemental corrections
    # (SPEC §6 item 5); a shape that can't be restated is refused, not reported wrong.
    def check_corrections!
      problem = correction_problem
      raise NotReady, problem if problem
    end

    # A non-money revision's label corrections (RevisionLabels), on the rows,
    # the header's wage determinations and the workers. Amounts are never read
    # or written here.
    def apply_labels(snapshot, labels)
      return snapshot if RevisionLabels.count(labels).zero?

      snapshot = snapshot.deep_dup
      classifications = labels.fetch("classifications").index_by { |entry| entry["classification_id"] }
      modifications = labels.fetch("wd_modifications").index_by { |entry| RevisionLabels.wd_key(entry) }
      identifiers = labels.fetch("worker_identifiers").to_h { |entry| [ entry["employee_id"], entry["worker_identifier"] ] }
      relabel = lambda do |references|
        sort_references(references.map do |ref|
          entry = modifications[RevisionLabels.wd_key(ref)]
          entry ? ref.merge("modification_number" => entry["corrected_modification_number"]) : ref
        end)
      end
      snapshot["wd_references"] = relabel.call(snapshot.fetch("wd_references"))
      snapshot.fetch("rows").each do |row|
        if (entry = classifications[row["classification_id"]])
          row["classification_code"] = entry["code"]
          row["classification_name"] = entry["name"]
        end
        row["wd_references"] = relabel.call(row.fetch("wd_references"))
      end
      snapshot.fetch("workers").each do |worker|
        worker["worker_identifier"] = identifiers.fetch(worker["employee_id"], worker["worker_identifier"])
      end
      snapshot
    end

    def header
      {
        "company_name" => @company.name,
        # The contractor's business address the WH-347 prints, frozen at build.
        "company_address" => @company.full_address.to_s.split("\n").map(&:strip).compact_blank.join(", "),
        "project" => {
          "code" => @project.code, "name" => @project.name, "contractor_role" => @project.contractor_role,
          "contract_number" => @project.contract_number, "subcontract_number" => @project.subcontract_number,
          "prime_contractor_name" => @project.prime_contractor_name, "contracting_agency_name" => @project.contracting_agency_name,
          "project_location" => @project.project_location
        },
        "week_starting_on" => @week_start.iso8601,
        "week_ending_on" => @week_end.iso8601,
        "days" => week_days.map(&:iso8601)
      }
    end

    # The WH-347's 7 day columns. Lines come by workweek_started_on, so a date the week doesn't hold shows no hours.
    def week_days
      (@week_start..@week_end).to_a
    end

    def no_work_snapshot
      {
        "schema_version" => SCHEMA_VERSION,
        "no_work_performed" => true
      }.merge(header).merge(
        "wd_references" => wd_references_in_effect,
        "sources" => { "pay_period_ids" => [], "payroll_item_ids" => [], "line_ids" => [] },
        "rows" => [],
        "workers" => [],
        "totals" => totals([]),
        "tie_out" => tie_out([], [])
      )
    end

    def work_snapshot
      rows = build_rows
      workers = build_workers
      {
        "schema_version" => SCHEMA_VERSION,
        "no_work_performed" => false
      }.merge(header).merge(
        "wd_references" => sort_references(rows.flat_map { |row| row.fetch("wd_references") }),
        "sources" => work_sources,
        "rows" => rows,
        "workers" => workers,
        "totals" => totals(rows),
        "tie_out" => tie_out(rows, workers)
      )
    end

    # The supplemental corrections are named only when there are any, so a
    # week without one keeps the snapshot it always had.
    def work_sources
      sources = {
        "pay_period_ids" => lines.map(&:pay_period_id).uniq.sort,
        "payroll_item_ids" => lines.map(&:payroll_item_id).uniq.sort,
        "line_ids" => lines.map(&:id).sort
      }
      sources["correction_payroll_item_ids"] = corrections.map(&:id).sort if corrections.any?
      sources
    end

    # The wage determinations whose dates overlap a date the week holds, for
    # a No Work report's header.
    def wd_references_in_effect
      regimes = CertifiedPayrollProjectRegime.where(company_id: @company.id, project_id: @project.id).index_by(&:id)
      references = CertifiedPayrollWageDetermination.where(company_id: @company.id, project_id: @project.id)
        .where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", @week.last, @week.first).filter_map do |wd|
          # The SQL bound is first..last; a week split by two changes then skips the gap between its dates.
          next unless @week.overlaps?(wd.effective_on, wd.ends_on)

          regime = regimes[wd.project_regime_id]
          next unless regime && @week.overlaps?(regime.effective_on, regime.ends_on)

          { "regime_key" => regime.regime_key, "wd_number" => wd.wd_number, "modification_number" => wd.modification_number }
        end
      sort_references(references)
    end

    def line_references(line)
      self.class.line_references(line)
    end

    # The wage determination references a frozen line carries, before any label correction
    # (a class method, so `private` above doesn't apply).
    def self.line_references(line)
      Array(line.regime_floors).filter_map do |floor|
        next if floor["wd_number"].blank?

        { "regime_key" => floor["regime_key"], "wd_number" => floor["wd_number"], "modification_number" => floor["modification_number"].to_s }
      end
    end

    def sort_references(references)
      references.uniq.sort_by do |ref|
        modification = ref.fetch("modification_number").to_s
        [ ref.fetch("wd_number"), modification[/\d+/].to_i, modification, ref.fetch("regime_key") ]
      end
    end

    def line_order(line)
      [ line.work_date, line.started_at ? 0 : 1, line.started_at || Time.at(0), line.sequence_in_day, line.pay_period_id, line.id ]
    end

    def employee_order(employee)
      [ employee.last_name.to_s.downcase, employee.first_name.to_s.downcase, employee.id ]
    end

    def row_groups
      groups = lines.group_by do |line|
        [ line.employee_id, line.classification_id, self.class.rate(line.applied_basic_rate), line.is_apprentice,
          line.apprentice_level.to_s, line.apprentice_ratio_override_to_journeyworker ]
      end
      groups.values.flat_map { |group| split_by_premium(group) }
        .sort_by { |group| employee_order(group.first.employee) + line_order(group.min_by { |line| line_order(line) }) }
    end

    # Premiums compare as numbers (a string sort would put "10.0000" before
    # "8.7400"); straight-time-only lines join the lowest premium's row.
    def split_by_premium(group)
      premiums = group.select { |line| line.overtime_hours.positive? }.map { |line| BigDecimal(self.class.rate(line.ot_premium_rate)) }.uniq
      return [ group ] if premiums.size <= 1

      buckets = premiums.sort.index_with { [] }
      lowest = premiums.min
      group.each do |line|
        key = line.overtime_hours.positive? ? BigDecimal(self.class.rate(line.ot_premium_rate)) : lowest
        buckets.fetch(key) << line
      end
      buckets.values
    end

    def build_rows
      row_groups.each_with_index.map do |group, index|
        first = group.first
        regular = group.sum(ZERO) { |line| line.regular_hours }
        overtime = group.sum(ZERO) { |line| line.overtime_hours }
        st_basic = group.sum(ZERO) { |line| line.st_basic_amount }
        premium = group.sum(ZERO) { |line| line.ot_premium_amount }
        cash = group.sum(ZERO) { |line| line.cash_fringe_amount }
        premium_rate = group.find { |line| line.overtime_hours.positive? }&.ot_premium_rate
        basic = first.applied_basic_rate
        {
          "entry_number" => index + 1,
          "employee_id" => first.employee_id,
          "worker_name" => first.employee.full_name,
          "classification_id" => first.classification_id,
          "classification_code" => first.classification_code,
          "classification_name" => first.classification_name,
          "apprentice" => first.is_apprentice && !first.apprentice_ratio_override_to_journeyworker,
          "apprentice_level" => first.apprentice_level,
          "daily" => week_days.map do |day|
            day_lines = group.select { |line| line.work_date == day }
            { "date" => day.iso8601, "st_hours" => self.class.rate(day_lines.sum(ZERO, &:regular_hours)),
              "ot_hours" => self.class.rate(day_lines.sum(ZERO, &:overtime_hours)) }
          end,
          "st_hours" => self.class.rate(regular),
          "ot_hours" => self.class.rate(overtime),
          # Column 6A: the basic rate; the OT rate is basic + premium (SPEC §5.2 step 7). Cents are for display only.
          "basic_rate" => self.class.rate(basic),
          "basic_rate_display" => self.class.money(basic.round(2, BigDecimal::ROUND_HALF_UP)),
          "ot_premium_rate" => premium_rate && self.class.rate(premium_rate),
          "ot_rate" => premium_rate && self.class.rate(basic + premium_rate),
          "ot_rate_display" => premium_rate && self.class.money((basic + premium_rate).round(2, BigDecimal::ROUND_HALF_UP)),
          "cash_in_lieu_rates" => group.map { |line| self.class.rate(line.applied_cash_fringe_rate) }.uniq.sort,
          # Column 6B: the actual plan credit (SPEC §6 item 1); 6C: cash paid in lieu of fringes. Weekly totals.
          "fringe_credit_total" => self.class.money(credit_total(group, :actual_plan_fringe_credit)),
          "applied_wd_fringe_credit_total" => self.class.money(credit_total(group, :applied_wd_fringe_credit)),
          "cash_in_lieu_total" => self.class.money(cash),
          "st_basic_amount" => self.class.money(st_basic),
          "ot_premium_amount" => self.class.money(premium),
          "project_gross" => self.class.money(st_basic + premium + cash),
          "wd_references" => sort_references(group.flat_map { |line| line_references(line) }),
          "line_ids" => group.map(&:id).sort
        }
      end
    end

    # Plan credit is an hourly rate on every hour worked; the weekly total is
    # rounded once per row, half up.
    def credit_total(group, field)
      group.sum(ZERO) { |line| line.public_send(field) * line.hours_worked }.round(2, BigDecimal::ROUND_HALF_UP)
    end

    def build_workers
      lines.group_by(&:employee).sort_by { |employee, _| employee_order(employee) }.map do |employee, employee_lines|
        items = employee_lines.map(&:payroll_item).uniq.sort_by(&:id)
        {
          "employee_id" => employee.id,
          "worker_name" => employee.full_name,
          # The WH-347's name columns (1B, 1C, 1D), frozen at build; the middle name only as its initial.
          "last_name" => employee.last_name.to_s,
          "first_name" => employee.first_name.to_s,
          "middle_initial" => employee.middle_name.to_s.strip[0].to_s,
          "worker_identifier" => worker_identifier(employee),
          "payroll_item_ids" => items.map(&:id),
          "all_work" => all_work(items, items.flat_map { |item| corrections_by_item.fetch(item.id, []) })
        }
      end
    end

    # The form shows the last four SSN digits or a worker ID only (SPEC §6
    # item 1); the full number never enters the snapshot. The worker ID is
    # company-scoped and never the global employees.id (WorkerId).
    def worker_identifier(employee)
      last_four = employee.ssn_last_four
      last_four ? "XXX-XX-#{last_four}" : WorkerId.call(company_id: @company.id, employee_id: employee.id)
    end

    def corrections_by_item
      @corrections_by_item ||= corrections.group_by(&:correction_for_payroll_item_id)
    end

    # The paychecks' figures plus their supplemental corrections' deltas: the
    # corrected paychecks (29 CFR 5.5(a)(3)(i) actual wages paid).
    def all_work(items, supplementals = [])
      paid = items + supplementals
      gross = paid.sum(ZERO) { |item| item.gross_pay.to_d }
      total = paid.sum(ZERO) { |item| item.total_deductions.to_d }
      net = paid.sum(ZERO) { |item| item.net_pay.to_d }
      withholding = paid.sum(ZERO) { |item| item.withholding_tax.to_d + item.additional_withholding.to_d }
      social_security = paid.sum(ZERO) { |item| item.social_security_tax.to_d }
      medicare = paid.sum(ZERO) { |item| item.medicare_tax.to_d }
      other = other_deductions(paid, total - withholding - social_security - medicare)
      figures = {
        "paycheck_covers" => items.map { |item| { "start_date" => item.pay_period.start_date.iso8601, "end_date" => item.pay_period.end_date.iso8601,
                                                    "pay_date" => item.pay_period.pay_date.iso8601 } },
        "gross" => self.class.money(gross),
        "deductions" => {
          "withholding_tax" => self.class.money(withholding),
          "social_security_tax" => self.class.money(social_security),
          "medicare_tax" => self.class.money(medicare),
          "other" => other,
          "total" => self.class.money(total)
        },
        "net" => self.class.money(net),
        # Non-taxable additions (reimbursements and the like) paid with the check, so gross - deductions + this = net.
        "other_net_additions" => self.class.money(net - (gross - total))
      }
      return figures if supplementals.empty?

      # Each supplemental correction included above, with its deltas, so the restated figures can be traced.
      figures.merge("corrections" => supplementals.sort_by(&:id).map do |item|
        { "payroll_item_id" => item.id, "corrects_payroll_item_id" => item.correction_for_payroll_item_id,
          "pay_date" => item.pay_period.pay_date.iso8601, "gross" => self.class.money(item.gross_pay.to_d),
          "total_deductions" => self.class.money(item.total_deductions.to_d), "net" => self.class.money(item.net_pay.to_d) }
      end)
    end

    # The itemized "Other" deductions: retirement, the paycheck's typed
    # deduction rows, and any remainder (loan worksheet amounts, custom
    # deductions, adjustments) under one line, so the items always add up to
    # the paycheck's total deductions.
    def other_deductions(items, other_total)
      amounts = Hash.new(ZERO)
      items.each do |item|
        amounts["Retirement"] += item.retirement_payment.to_d
        amounts["Roth retirement"] += item.roth_retirement_payment.to_d
        item.payroll_item_deductions.each do |row|
          next if row.employer_contribution?

          amounts[row.label] += row.amount.to_d
        end
      end
      # reject returns a plain Hash (no default), so the remainder adds to an explicit zero.
      amounts = amounts.reject { |_, amount| amount.zero? }
      remainder = other_total - amounts.values.sum(ZERO)
      amounts["Other deductions"] = (amounts["Other deductions"] || ZERO) + remainder unless remainder.zero?
      amounts = amounts.reject { |_, amount| amount.zero? }
      amounts.sort_by { |label, _| label }.map { |label, amount| { "label" => label, "amount" => self.class.money(amount) } }
    end

    def totals(rows)
      sum = ->(field) { self.class.money(rows.sum(ZERO) { |row| BigDecimal(row.fetch(field)) }) }
      {
        "workers" => rows.map { |row| row.fetch("employee_id") }.uniq.size,
        "rows" => rows.size,
        "st_hours" => self.class.rate(rows.sum(ZERO) { |row| BigDecimal(row.fetch("st_hours")) }),
        "ot_hours" => self.class.rate(rows.sum(ZERO) { |row| BigDecimal(row.fetch("ot_hours")) }),
        "fringe_credit_total" => sum.call("fringe_credit_total"),
        "cash_in_lieu_total" => sum.call("cash_in_lieu_total"),
        "project_gross" => sum.call("project_gross")
      }
    end

    # Tie-out hashes: the frozen lines the report read, and its money figures
    # alone (so a later non-money revision can prove its amounts didn't move).
    # Stored as evidence; revisions recompute both (Reports.money_sha256,
    # Reports.record_sha256) rather than trust a digest an older formula wrote.
    def tie_out(rows, workers)
      { "lines_sha256" => self.class.lines_digest(lines), "money_sha256" => self.class.money_digest(rows, workers) }
    end
  end
end
