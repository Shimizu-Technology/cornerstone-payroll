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
      error = availability_error || rate.error || paycheck_error(employee, item, source, rate)
      earlier = PayrollIntake::ClientPaidLeave.on(item)
      proposal = {
        hours: PayrollIntake::ExtraHoursPolicy.format_hours(row["hours"]), note: row["note"], error: error,
        in_files: ExtraHoursPaycheck.file_row?(source),
        wage_rate_options: rate&.options.to_a, selected_wage_rate_id: rate&.selected&.dig(:id),
        # Someone without saved jobs has one rate and no job id to choose.
        wage_rate_chosen: rate&.selected.present?,
        wage_rate_source: rate&.source,
        previous_value: earlier && PayrollIntake::ExtraHoursPolicy.format_hours(earlier["hours"]),
        **time_off_jobs(employee, item, source)
      }
      proposal.merge(paid_leave_basis: basis(proposal, item))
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

      entries = (@approved[change[:employee_id].to_i] ||= [])
      before = entries.select { |entry| entry[:employee_wage_rate_id] == job[:id] }.sum(0.to_d) { |entry| entry[:hours].to_d }
      rate = job[:rate].to_d
      pay = PayrollEarningsRounding.line_amount((before + hours) * rate) - PayrollEarningsRounding.line_amount(before * rate)
      entries << { change_index: change[:change_index], hours: hours.to_s("F"), submitted_hours: change[:hours],
        employee_wage_rate_id: job[:id], label: job[:label], rate: job[:rate] }
      value = PayrollIntake::ExtraHoursPolicy.format_hours(hours)
      { reviewed_value: value, applied_value: value, reason: input[:reason], employee_wage_rate_id: job[:id], wage_rate_label: job[:label],
        wage_rate: job[:rate], gross_pay_delta: format("%.2f", pay) }
    end

    # Earlier approved paid time off still on this pay run's paychecks. Every
    # one is replaced by this review's or named as a removal.
    def earlier(lock_paychecks: false)
      items = @period.payroll_items.includes(:employee)
      items = items.lock if lock_paychecks
      items.filter_map do |item|
        evidence = PayrollIntake::ClientPaidLeave.on(item)
        next unless evidence

        { employee_id: item.employee_id, employee_name: item.employee.full_name,
          hours: PayrollIntake::ExtraHoursPolicy.format_hours(evidence["hours"]) }
      end
    end

    # Adds the approved hours to the import's rows. Runs after every other
    # client change has settled them.
    def apply_to!(rows, earlier:, decisions:, confirmed_removal_ids:, source_employee_ids:)
      refuse_same_time_twice!(decisions)
      no_pay = decisions.select { |decision| decision[:decision] == "no_pay" }.map { |decision| decision[:employee_id].to_i }
      earlier = earlier.reject { |entry| no_pay.include?(entry[:employee_id]) }
      removals = earlier.reject { |entry| @approved.key?(entry[:employee_id]) }
      confirm_removals!(removals, confirmed_removal_ids)

      @approved.each { |employee_id, entries| add_row!(rows, employee_id, entries, source_employee_ids) }
      removals.each do |entry|
        found = rows.select { |row| row[:employee_id].to_i == entry[:employee_id] }
        found.each { |row| row[:client_paid_leave] = [] }
        rows << { employee_id: entry[:employee_id], client_paid_leave_only: true, client_paid_leave: [] } if found.empty?
      end
      keep_typed_hours!(rows, decisions)
    end

    # People whose approved hours must be on a saved paycheck when the import
    # finishes, with what was approved.
    def approved_hours
      @approved.transform_values { |entries| entries.sum(0.to_d) { |entry| entry[:hours].to_d } }
    end

    private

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
      typed = typed_hours(item, source)
      jobs = typed_job_hours(item, source)
      if typed.positive? || jobs.any?
        message = PayrollIntake::ClientPaidLeave.already_there(name, typed, jobs: jobs)
        message += " This import replaces hours typed on a job, so if you keep yours, type them again after it." if jobs.any? && file_hours?(source)
        return message
      end

      file_job_error(employee, source) || unpriced_job_error(employee, item, source, rate)
    end

    # The files bring this person's worked hours, replacing the saved ones.
    def file_hours?(source)
      ExtraHoursPaycheck.file_row?(source) && !source[:workbook_only]
    end

    # Worked hours staff typed on a job kept for time off: paid time off
    # already there. Not the client's own earlier extra hours, which this
    # review replaces or takes off, nor hours the last file put there when
    # this one replaces them.
    def typed_job_hours(item, source)
      jobs = PayrollIntake::TimeOffJobs.on_paycheck(PayrollIntake::ClientPaidLeave.without(item))
      return jobs if jobs.empty?

      date = @period.end_date
      earlier = item.custom_columns_data.to_h["client_change_evidence"].to_h
      if earlier["kind"] == "extra_hours"
        with, before = %w[applied_allocations baseline_allocations].map { |key| PayrollIntake::TimeOffJobs.hours(item.employee, date, earlier[key]) }
        jobs = jobs.to_h { |label, hours| [ label, hours - [ with.fetch(label, 0) - before.fetch(label, 0), 0 ].max ] }
      end
      jobs = jobs.to_h { |label, hours| [ label, hours == last_file_job_hours(item, label) ? 0.to_d : hours ] } if file_hours?(source)
      jobs.select { |_label, hours| hours.positive? }
    end

    def last_file_job_hours(item, label)
      data = item.custom_columns_data.to_h
      chosen = data["mosa_wage_rate_choice"].to_h["employee_wage_rate_id"]
      job = chosen && item.wage_rate_hours.find { |entry| entry["employee_wage_rate_id"].to_s == chosen.to_s }
      return unless job && PayrollIntake::TimeOffJobs.hours(item.employee, @period.end_date, [ job ]).key?(label)

      data["imported_hours"].to_h.values_at("regular_hours", "overtime_hours").sum(0.to_d, &:to_d)
    end

    # Staff can put the file's worked hours on any job. On a time-off job they
    # would be the same time off, paid twice.
    def file_job_error(employee, source)
      return unless file_hours?(source) && source[:selected_wage_rate_id].present?

      hours = source[:regular_hours].to_d + source[:overtime_hours].to_d
      job = PayrollIntake::TimeOffJobs.hours(employee, @period.end_date, [ { employee_wage_rate_id: source[:selected_wage_rate_id], regular_hours: hours } ])
      return if job.empty? || PayrollIntake::TimeOffJobs.only_kind?(employee, @period.end_date)

      "The file’s #{PayrollIntake::TimeOffJobs.named(job)} for #{employee.full_name} would be paid beside this paid time off. " \
        "Choose their work job for the file’s hours, or choose “Don’t apply this change” and say why."
    end

    # The jobs whose worked hours count as time off, so the page can say so as
    # staff choose jobs. For somebody with no other kind of job, a note to
    # check instead.
    def time_off_jobs(employee, item, source)
      return {} unless employee

      date = @period.end_date
      own = PayrollIntake::ClientPaidLeave.without(item)
      if PayrollIntake::TimeOffJobs.only_kind?(employee, date, own&.wage_rate_hours)
        worked = file_hours?(source) ? source[:regular_hours].to_d + source[:overtime_hours].to_d :
          [ own&.hours_worked, own&.overtime_hours, own&.holiday_hours ].sum(0.to_d) { |hours| hours.to_d }
        return {} unless worked.positive?

        return { notice: "#{employee.full_name} has no job for regular work, only #{employee.wage_rates_on(date).map(&:label).to_sentence}. " \
          "This payroll also has #{PayrollIntake::ExtraHoursPolicy.format_hours(worked)} worked hours for them. Make sure those aren’t this same time off." }
      end

      { time_off_job_ids: employee.wage_rates_on(date).select { |rate| PayrollIntake::TimeOffJobs.time_off?(rate.label) }.map(&:id).presence }
    end

    # The client can send the same vacation as hours on a time-off job and as
    # paid time off.
    def refuse_same_time_twice!(decisions)
      decisions.each do |decision|
        next unless decision[:kind] == "extra_hours" && decision[:decision] == "apply" && @approved.key?(decision[:employee_id].to_i)

        employee = Employee.find_by!(id: decision[:employee_id], company_id: @period.company_id)
        next if PayrollIntake::TimeOffJobs.only_kind?(employee, @period.end_date)

        job = PayrollIntake::TimeOffJobs.hours(employee, @period.end_date,
          [ { employee_wage_rate_id: decision[:employee_wage_rate_id], label: decision[:wage_rate_label], regular_hours: decision[:applied_value] || decision[:reviewed_value] } ])
        next if job.empty?

        raise ArgumentError, "The client sent #{PayrollIntake::TimeOffJobs.named(job)} and also paid time off for #{employee.full_name}, so the same time could be paid twice. " \
          "Choose “Don’t apply this change” for one of them."
      end
    end

    # Paid time off on the paycheck that neither this client nor the last
    # payroll file put there.
    def typed_hours(item, source)
      hours = PayrollIntake::ClientPaidLeave.total(PayrollIntake::ClientPaidLeave.without(item))
      return hours unless hours.positive? && source&.key?(:pto_hours)

      hours == last_file_hours(item) ? 0.to_d : hours
    end

    def last_file_hours(item)
      row = PayrollIntakeRow.where(applied_payroll_item_id: item.id, status: "applied").order(:id).last
      return 0.to_d unless row

      (row.staff_overrides.to_h["pto_hours"].presence || row.source_payload.to_h["pto_hours"]).to_d
    end

    # The files' worked hours are paid at the rate on the person's profile
    # when they have nothing to choose from. If no job has that rate, their
    # worked hours can't be told apart from paid time off at a job's rate.
    def unpriced_job_error(employee, item, source, rate)
      own = PayrollIntake::ClientPaidLeave.without(item)
      file_writes = source && !source[:workbook_only]
      worked = file_writes ? source[:regular_hours].to_d + source[:overtime_hours].to_d :
        [ own&.hours_worked, own&.overtime_hours, own&.holiday_hours ].sum(0.to_d) { |value| value.to_d }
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
        raise ArgumentError, "#{employee.full_name} must have exactly one included import row. Resolve the client change before applying."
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

    # A payroll file replaces the whole paycheck, so hours staff typed for
    # somebody whose client change they declined are carried over it.
    def keep_typed_hours!(rows, decisions)
      declined = decisions.select { |decision| decision[:kind] == KIND && decision[:decision] == "decline" }.map { |decision| decision[:employee_id].to_i }
      rows.each do |row|
        employee_id = row[:employee_id].to_i
        next unless declined.include?(employee_id) && !@approved.key?(employee_id) && row.key?(:pto_hours)

        item = @period.payroll_items.find_by(employee_id: employee_id)
        next unless item && typed_hours(item, row).positive?

        row[:keep_typed_paid_leave] = true
      end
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

    def verify_preview!(change, input, previewed)
      expected = previewed["#{@submission.id}:#{change[:change_index]}"].to_h.stringify_keys
      token = expected["preview_token"].to_s
      sent = input[:preview_token].to_s
      raise ArgumentError, "Preview is missing for #{change[:employee_name]}. Preview again before applying." if token.blank?
      return if sent.bytesize == token.bytesize && ActiveSupport::SecurityUtils.secure_compare(sent, token) &&
        expected["paid_leave_basis"] == change[:paid_leave_basis]

      raise ArgumentError, "Something about #{change[:employee_name]}’s paid time off changed since this preview was opened. Preview again before applying."
    end

    # item: worked hours aren't an error for somebody with only time-off jobs,
    # but a change to them needs a new look.
    def basis(proposal, item)
      own = PayrollIntake::ClientPaidLeave.without(item) if proposal[:notice]
      Digest::SHA256.hexdigest([ proposal.slice(:hours, :error, :in_files, :wage_rate_options, :selected_wage_rate_id, :previous_value),
        own&.hours_worked, own&.overtime_hours, own&.holiday_hours ].to_json)
    end

    def money(value)
      format("$%.2f", value)
    end
  end
end
