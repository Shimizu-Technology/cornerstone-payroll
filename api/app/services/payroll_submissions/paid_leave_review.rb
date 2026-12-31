# frozen_string_literal: true

require "digest"

module PayrollSubmissions
  # The client's vacation or other paid time off in the import review: what
  # staff see for each person, what they may apply, and the rows that put it
  # on (or take it off) the paycheck once every change is decided.
  # PayrollIntake::ClientPaidLeave does the paycheck work.
  class PaidLeaveReview
    KIND = "paid_leave"

    def initialize(submission:, pay_period:)
      @submission = submission
      @period = pay_period
      @approved = {}
    end

    # source: this person's row in the files, if any.
    def proposal(row, employee:, item:, source:, availability_error:)
      rate = employee && !availability_error ? PaidLeaveRate.for(employee, @period) : nil
      error = availability_error || rate.error || only_time_off_jobs_error(employee) || paycheck_error(employee, item, source, rate)
      earlier = PayrollIntake::ClientPaidLeave.on(item)
      proposal = {
        hours: PayrollIntake::ExtraHoursPolicy.format_hours(row["hours"]), note: row["note"], error: error,
        in_files: ExtraHoursPaycheck.file_row?(source),
        wage_rate_options: rate&.options.to_a, selected_wage_rate_id: rate&.selected&.dig(:id),
        # Someone without saved jobs has one rate and no job id to choose.
        wage_rate_chosen: rate&.selected.present?,
        wage_rate_source: rate&.source,
        previous_value: earlier && PayrollIntake::ExtraHoursPolicy.format_hours(earlier["hours"])
      }
      proposal.merge(paid_leave_basis: basis(proposal))
    end

    # Staff's decision on one change, checked and kept until apply_to!.
    # Returns what to record with the decision.
    def approve!(change, input, previewed:)
      name = change[:employee_name]
      verify_preview!(change, input, previewed)
      hours = begin
        PayrollIntake::ExtraHoursPolicy.parse_positive_hours!(input[:hours].presence || change[:hours], label: "vacation hours")
      rescue ArgumentError => e
        raise ArgumentError, "#{name}: #{e.message}"
      end
      reason = input[:reason].to_s.strip
      if hours != change[:hours].to_d && !(reason.present? && reason.length <= 1000)
        raise ArgumentError, "Enter a reason (up to 1000 characters) for changing #{name}'s client entry."
      end

      options = change[:wage_rate_options]
      job = if input.key?(:employee_wage_rate_id) && input[:employee_wage_rate_id].present?
        options.find { |option| option[:id].to_s == input[:employee_wage_rate_id].to_s }
      elsif change[:wage_rate_chosen]
        options.find { |option| option[:id].to_s == change[:selected_wage_rate_id].to_s }
      end
      raise ArgumentError, "Choose which job’s rate pays #{name}’s paid time off." unless job

      # One total on one job, so the check pays exactly what the review showed.
      total = @approved[change[:employee_id].to_i]&.sole || { hours: "0", employee_wage_rate_id: job[:id], label: job[:label], rate: job[:rate], amount: "0.00" }
      raise ArgumentError, "Choose the same job for all of #{name}’s paid time off." unless total[:employee_wage_rate_id] == job[:id]

      together = total[:hours].to_d + hours
      amount = PayrollEarningsRounding.line_amount(together * job[:rate].to_d)
      pay = amount - total[:amount].to_d
      @approved[change[:employee_id].to_i] = [ total.merge(hours: together.to_s("F"), amount: format("%.2f", amount)) ]
      value = PayrollIntake::ExtraHoursPolicy.format_hours(hours)
      { reviewed_value: value, applied_value: value, reason: input[:reason], employee_wage_rate_id: job[:id], wage_rate_label: job[:label],
        wage_rate: job[:rate], gross_pay_delta: format("%.2f", pay) }
    end

    # Earlier approved paid time off this import can still change. Every one is
    # replaced by this review's or named as a removal.
    def earlier(lock_paychecks: false)
      paychecks(lock: lock_paychecks).filter_map do |item|
        evidence = PayrollIntake::ClientPaidLeave.on(item)
        next unless evidence

        { employee_id: item.employee_id, employee_name: item.employee.full_name,
          hours: PayrollIntake::ExtraHoursPolicy.format_hours(evidence["hours"]) }
      end
    end

    # Paychecks whose paid time off is staff's while the client's answer isn't
    # the one staff last dealt with. The import leaves that pay alone, so staff
    # check it themselves.
    def changed_by_staff
      paychecks.filter_map do |item|
        had_sent = PayrollIntake::ClientPaidLeave.sent(item)
        now = sent_now.fetch(item.employee_id, 0.to_d)
        next if had_sent.nil? || had_sent == now || PayrollIntake::ClientPaidLeave.owner(item) != "staff"

        { employee_id: item.employee_id, employee_name: item.employee.full_name,
          **{ had_sent: had_sent, sends_now: now, on_paycheck: PayrollIntake::ClientPaidLeave.total(item) }.transform_values { |hours| PayrollIntake::ExtraHoursPolicy.format_hours(hours) } }
      end
    end

    # Adds the approved hours to the import's rows. Runs after every other
    # client change has settled them.
    def apply_to!(rows, earlier:, decisions:, confirmed_removal_ids:, confirmed_changed_ids:, source_employee_ids:)
      refuse_same_time_twice!(decisions)
      no_pay = decisions.select { |decision| decision[:decision] == "no_pay" }.map { |decision| decision[:employee_id].to_i }
      earlier = earlier.reject { |entry| no_pay.include?(entry[:employee_id]) }
      removals = earlier.reject { |entry| @approved.key?(entry[:employee_id]) }
      confirm_removals!(removals, confirmed_removal_ids)
      changed = changed_by_staff.reject { |entry| no_pay.include?(entry[:employee_id]) }
      confirm_changed!(changed, confirmed_changed_ids)
      @decided = @approved.merge(removals.to_h { |entry| [ entry[:employee_id], [] ] })

      @approved.each { |employee_id, entries| add_row!(rows, employee_id, entries, source_employee_ids) }
      removals.each do |entry|
        found = rows.select { |row| row[:employee_id].to_i == entry[:employee_id] }
        found.each { |row| row[:client_paid_leave] = [] }
        rows << { employee_id: entry[:employee_id], client_paid_leave_only: true, client_paid_leave: [] } if found.empty?
      end
    end

    # Each person this review decided for: their approved entries, or none for
    # a removal. The saved paychecks must match when the import finishes.
    def decided
      @decided || {}
    end

    # Staff have dealt with this answer. Called once the import has saved.
    def record_sent!
      @period.payroll_items.find_each { |item| PayrollIntake::ClientPaidLeave.record_sent!(item, sent_now.fetch(item.employee_id, 0.to_d)) }
    end

    private

    def sent_now
      @sent_now ||= @submission.change_rows.select { |row| row["kind"] == KIND && !row["skipped"] }
        .group_by { |row| row["employee_id"].to_i }.transform_values { |rows| rows.sum(0.to_d) { |row| row["hours"].to_d } }
    end

    def paychecks(lock: false)
      items = @period.payroll_items.includes(:employee)
      lock ? items.lock : items
    end

    # Why these hours can't go on this paycheck, before anyone applies them.
    def paycheck_error(employee, item, source, rate)
      name = employee.full_name
      file_hours = source && source[:pto_hours].to_d
      if file_hours&.positive?
        return "The payroll file already has #{PayrollIntake::ExtraHoursPolicy.format_hours(file_hours)} hours of paid time off for #{name}. " \
          "Use the file’s hours, or take them out of the file."
      end
      return unless item || source

      if item && (PayrollWageRateInput.source_locked?(item) || Timekeeping::NativeExactPay.requires_buckets?(item))
        return "#{name}’s hours come from the time clock. Enter their paid time off in the payroll worksheet."
      end
      # A file with a PTO column replaces what the last one put there.
      replaced = PayrollIntake::ClientPaidLeave.owner(item).in?([ nil, "client", *("file" if source&.key?(:pto_hours)) ])
      other = replaced ? 0.to_d : PayrollIntake::ClientPaidLeave.total(item)
      jobs = file_hours?(source) ? file_job_hours(employee, source) : typed_job_hours(item)
      return PayrollIntake::ClientPaidLeave.already_there(name, other, jobs: jobs) if other.positive? || jobs.any?

      (saved_job_error(item, rate) unless file_hours?(source)) || unpriced_job_error(employee, item, source, rate)
    end

    # The files bring this person's worked hours, replacing the saved ones.
    def file_hours?(source)
      ExtraHoursPaycheck.file_row?(source) && !source[:workbook_only]
    end

    # Staff can put the file's worked hours on a time-off job.
    def file_job_hours(employee, source)
      PayrollIntake::TimeOffJobs.hours(employee, @period.end_date, [ { employee_wage_rate_id: source[:selected_wage_rate_id],
        regular_hours: source[:regular_hours], overtime_hours: source[:overtime_hours] } ])
    end

    # Worked hours on a time-off job of the saved paycheck, except the client's
    # own earlier extra hours, which this review replaces or takes off.
    def typed_job_hours(item)
      jobs = PayrollIntake::TimeOffJobs.on_paycheck(item)
      earlier = item&.custom_columns_data.to_h["client_change_evidence"].to_h
      return jobs if jobs.empty? || earlier["kind"] != "extra_hours"

      with, before = %w[applied_allocations baseline_allocations].map { |key| PayrollIntake::TimeOffJobs.hours(item.employee, @period.end_date, earlier[key]) }
      jobs.to_h { |label, hours| [ label, hours - [ with.fetch(label, 0) - before.fetch(label, 0), 0 ].max ] }.select { |_label, hours| hours.positive? }
    end

    # The saved paycheck keeps its own jobs and rates here. A job staff choose
    # instead is checked when its hours go on.
    def saved_job_error(item, rate)
      return unless rate.selected

      PayrollIntake::ClientPaidLeave.saved_rate_error(PayrollIntake::ClientPaidLeave.without(item), [ { employee_wage_rate_id: rate.selected[:id], **rate.selected.slice(:label, :rate) } ])
    end

    # With no job for regular work, worked hours and paid time off can't be told
    # apart, so the client could have sent the same time as both.
    def only_time_off_jobs_error(employee)
      return unless PayrollIntake::TimeOffJobs.only_kind?(employee, @period.end_date)

      jobs = employee.wage_rates_on(@period.end_date).map(&:label).to_sentence
      "#{employee.full_name} only has jobs for time off (#{jobs}), so this could be the same time as their other hours. " \
        "Choose “Don’t apply this change”. If it’s still owed, enter it in the payroll worksheet after the import."
    end

    def worked_hours(item)
      [ item&.hours_worked, item&.overtime_hours, item&.holiday_hours ].sum(0.to_d) { |hours| hours.to_d }
    end

    # The client can send the same vacation as hours on a time-off job and as
    # paid time off.
    def refuse_same_time_twice!(decisions)
      decisions.each do |decision|
        next unless decision[:kind] == "extra_hours" && decision[:decision] == "apply" && @approved.key?(decision[:employee_id].to_i)

        employee = Employee.find_by!(id: decision[:employee_id], company_id: @period.company_id)
        job = PayrollIntake::TimeOffJobs.hours(employee, @period.end_date,
          [ { employee_wage_rate_id: decision[:employee_wage_rate_id], label: decision[:wage_rate_label], regular_hours: decision[:applied_value] || decision[:reviewed_value] } ])
        next if job.empty?

        raise ArgumentError, "The client sent #{PayrollIntake::TimeOffJobs.named(job)} and also paid time off for #{employee.full_name}, so the same time could be paid twice. " \
          "Choose “Don’t apply this change” for one of them."
      end
    end

    # The files' worked hours are paid at the rate on the person's profile
    # when they have nothing to choose from. If no job has that rate, their
    # worked hours can't be told apart from paid time off at a job's rate.
    def unpriced_job_error(employee, item, source, rate)
      own = PayrollIntake::ClientPaidLeave.without(item)
      file_writes = source && !source[:workbook_only]
      worked = file_writes ? source[:regular_hours].to_d + source[:overtime_hours].to_d :
        worked_hours(own)
      return unless worked.positive?
      return if file_writes ? source[:wage_rate_options].present? || source.key?(:pto_hours) : own.wage_rate_hours.any?

      paid_at = file_writes ? employee.payroll_rate_on(@period.end_date).to_d : own.pay_rate.to_d
      return if rate.options.any? { |option| option[:rate].to_d == paid_at }

      "#{employee.full_name}’s worked hours are paid at #{money(paid_at)}, which isn’t the rate of any of their jobs. Fix their rate, or enter their paid time off in the payroll worksheet."
    end

    def add_row!(rows, employee_id, entries, source_employee_ids)
      found = rows.select { |row| row[:employee_id].to_i == employee_id }
      employee = Employee.find_by!(id: employee_id, company_id: @period.company_id)
      if found.many? || (found.empty? && source_employee_ids.include?(employee_id.to_s))
        raise ArgumentError, "#{employee.full_name} must have exactly one included import row. Keep one row for them, or choose “Don’t apply this change” and say why."
      end

      row = found.first
      if row.nil? && @period.payroll_items.exists?(employee_id: employee_id)
        # Nothing else in this import is theirs, so only their paid time off changes.
        row = { employee_id: employee_id, client_paid_leave_only: true }
        rows << row
      elsif row.nil?
        row = PayrollImport::ImportService.new(@period).client_change_preview(employee)
        rows << row
      end
      # Without worked hours, the paid time off names the job.
      if row[:payroll_setup_only] && (row[:selected_wage_rate_id].blank? || row[:wage_rate_needs_review])
        row.merge!(selected_wage_rate_id: entries.first[:employee_wage_rate_id], wage_rate_needs_review: false)
      end
      row[:missing_revel_hours_with_deductions] = false if row.key?(:missing_revel_hours_with_deductions)
      row.merge!(client_paid_leave: entries, client_paid_leave_submission: { submission_id: @submission.id, revision: @submission.revision })
    end

    def confirm_removals!(removals, confirmed_ids)
      expected = removals.map { |entry| entry[:employee_id].to_s }.to_set
      confirmed = Array(confirmed_ids).map(&:to_s).to_set
      return if expected == confirmed

      missing = removals.reject { |entry| confirmed.include?(entry[:employee_id].to_s) }
      raise ArgumentError, "The list of earlier paid time off to remove changed. Check the current list before applying." if missing.empty?

      message = "Confirm that you want to remove earlier paid time off for #{missing.pluck(:employee_name).to_sentence} before applying."
      message.prepend("Reload this page and check the client changes again. ") if confirmed_ids.nil?
      raise ArgumentError, message
    end

    def confirm_changed!(changed, confirmed_ids)
      return if changed.map { |entry| entry[:employee_id].to_s }.to_set == Array(confirmed_ids).map(&:to_s).to_set

      raise ArgumentError, "The list of paychecks to check yourself is different now. Reload this page and check the list again." if changed.empty?
      raise ArgumentError, "Confirm that you will check the paid time off for #{changed.pluck(:employee_name).to_sentence}. Staff set those hours, and the client now sends a different number."
    end

    def verify_preview!(change, input, previewed)
      expected = previewed["#{@submission.id}:#{change[:change_index]}"].to_h.stringify_keys
      token = expected["preview_token"].to_s
      sent = input[:preview_token].to_s
      raise ArgumentError, "Preview is missing for #{change[:employee_name]}. Preview again before applying." if token.blank?
      return if sent.bytesize == token.bytesize && ActiveSupport::SecurityUtils.secure_compare(sent, token) &&
        expected["paid_leave_basis"] == change[:paid_leave_basis]

      raise ArgumentError, "Something about #{change[:employee_name]}’s paid time off changed since this preview was opened. Preview again before applying."
    end

    def basis(proposal)
      Digest::SHA256.hexdigest(proposal.slice(:hours, :error, :in_files, :wage_rate_options, :selected_wage_rate_id, :previous_value).to_json)
    end

    def money(value)
      format("$%.2f", value)
    end
  end
end
