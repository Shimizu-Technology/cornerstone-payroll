# frozen_string_literal: true

module PayrollIntake
  # Who owns a paycheck's paid time off (pto_hours, never regular or overtime
  # hours), and the client's approved hours as they go on and come off.
  #
  # One record on the paycheck names the owner and is never worked out from
  # totals:
  #   client  approved in an import review; follows the client's answers
  #   file    came in a payroll file; the next file replaces it
  #   staff   typed, edited or kept by staff; nothing but staff changes it,
  #           until they set PTO to 0
  # The record also has what the client last sent that staff dealt with, which
  # can differ from the hours staff approved.
  #
  # The client's hours go on last, on top of the paycheck's own hours and the
  # client's extra hours, and come off first, so everything beneath reads as if
  # they were never there. They only go on a paycheck with no other paid time
  # off (PTO hours, or worked hours on a time-off job).
  module ClientPaidLeave
    KEY = "paid_time_off"
    HOURS = %w[regular_hours overtime_hours holiday_hours pto_hours].freeze
    CLEAR = "In the payroll worksheet, choose Edit for them, set PTO to 0 and save. Then open this review again."

    module_function

    def record(item)
      item&.custom_columns_data.to_h[KEY].to_h
    end

    # nil without paid time off. Hours saved before owners were recorded are
    # staff's, except on a workbook's paycheck, where the next workbook has
    # always replaced them.
    def owner(item)
      return unless total(item).positive?

      record(item)["owner"] || (item.imported_by?("cornerstone_workbook") ? "file" : "staff")
    end

    # What the client's approved hours wrote, while they are the client's.
    def on(item)
      record(item) if owner(item) == "client"
    end

    # The hours in the client's last answer staff dealt with, or nil when the
    # client never sent any for this paycheck.
    def sent(item)
      record(item)["sent"]&.to_d
    end

    def record_sent!(item, hours)
      return if sent(item).to_d == hours

      item.update_columns(custom_columns_data: item.custom_columns_data.to_h.merge(KEY => record(item).merge("sent" => hours.to_s("F"))))
    end

    # Staff chose to keep the saved hours instead of an import's.
    def keep_for_staff!(item)
      saved = item.persisted? && PayrollItem.find(item.id)
      return unless saved && owner(saved)

      saved.update_columns(custom_columns_data: saved.custom_columns_data.to_h.merge(KEY => record(saved).slice("sent").merge("owner" => "staff")))
    end

    # The hours on this paycheck are the file's own.
    def record_file!(item)
      write!(item, "owner" => "file") if item.pto_hours.to_d.positive?
    end

    # A file with these hours would replace staff's, so staff are asked first.
    def replaces_staff?(item, hours)
      hours.to_d.positive? && owner(item) == "staff" && total(item) != hours.to_d
    end

    # Runs before every save. A change to paid time off that didn't record an
    # owner was made by staff.
    def track!(item)
      data = item.custom_columns_data.to_h
      saved = item.attribute_in_database("custom_columns_data").to_h
      record = data[KEY].to_h
      record = record.slice("sent").merge("owner" => "staff") if saved[KEY] == data[KEY] && edited?(item, saved)
      record = record.slice("sent") if total(item).zero?
      item.custom_columns_data = record.empty? ? data.except(KEY) : data.merge(KEY => record) unless record == data[KEY].to_h
    end

    # PTO hours on the paycheck, on the total or under a job.
    def total(item)
      return 0.to_d unless item

      [ item.pto_hours.to_d, item.wage_rate_hours.sum(0.to_d) { |entry| entry["pto_hours"].to_d } ].max
    end

    # The saved paycheck as it would be without the client's paid time off. A
    # separate copy, never saved.
    def without(item)
      return item unless item&.persisted? && on(item)

      PayrollItem.find(item.id).tap { |copy| take_off!(copy) }
    end

    # Takes the client's hours off and returns what was there, or nil. Hours
    # already on a time-off job are noted: staff confirmed those beside the
    # client's (TimeOffJobs.question), so putting the client's back is no
    # second payment.
    def take_off!(item)
      evidence = on(item)
      return unless evidence

      item.custom_columns_data = item.custom_columns_data.merge(KEY => evidence.slice("sent"))
      take_off_jobs!(item, evidence) if item.wage_rate_hours.any?
      item.pto_hours = 0
      evidence.merge("beside" => TimeOffJobs.on_paycheck(item))
    end

    # The same for any owner, while a file or timecard rewrites the hours.
    def hold!(item)
      return take_off!(item) if on(item)
      return unless owner(item)

      jobs = item.wage_rate_hours
      held = { "owner" => owner(item), "hours" => total(item), "rate" => item.pay_rate.to_d,
        "entries" => jobs.select { |job| job["pto_hours"].to_d.positive? }.map { |job| job.slice("employee_wage_rate_id", "source_bucket_key", "label", "rate").merge("hours" => job["pto_hours"]) } }
      item.wage_rate_hours = jobs.each { |job| job["pto_hours"] = 0.0 } if jobs.any?
      item.pto_hours = 0
      held
    end

    # Puts back what take_off! or hold! returned.
    def put_back!(item, held)
      if held["owner"] == "client"
        return put_on!(item, entries: held["entries"], submission_id: held["submission_id"], revision: held["revision"], beside: held["beside"].to_h)
      end

      entries = held["entries"]
      # Someone with no saved job is paid at the paycheck's own rate.
      entries = [] if entries.all? { |entry| entry["employee_wage_rate_id"].blank? && entry["label"] == PayrollSubmissions::RegularPayRate::LABEL }
      if entries.empty? && (jobs = item.wage_rate_hours).any?
        job = jobs.find { |row| row["rate"].to_d == held["rate"] } || job_at(item, held["rate"]) || jobs.first
        entries = [ job.slice("employee_wage_rate_id", "label", "rate").merge("hours" => held["hours"]) ]
      end
      entries.any? ? place!(item, entries) : item.pto_hours = held["hours"]
    end

    # entries: none, or one total: { hours:, employee_wage_rate_id:, label:, rate:, amount: }
    # beside: hours on time-off jobs staff already confirmed next to these.
    def put_on!(item, entries:, submission_id:, revision:, beside: {})
      entries = Array(entries).map { |entry| entry.to_h.deep_stringify_keys }
      return if entries.empty?

      name = item.employee.full_name
      jobs = TimeOffJobs.on_paycheck(item)
      jobs = {} if jobs.all? { |label, hours| hours <= beside.fetch(label, 0) }
      raise ArgumentError, already_there(name, total(item), jobs: jobs) if total(item).positive? || jobs.any?

      check_rates!(item, entries)
      rate_error = saved_rate_error(item, entries)
      raise ArgumentError, rate_error if rate_error

      hours = entries.sum(0.to_d) { |entry| entry["hours"].to_d }
      pay_rate = item.pay_rate
      placed = place!(item, entries)
      write!(item, "owner" => "client", "submission_id" => submission_id, "revision" => revision,
        "hours" => hours.to_s("F"), "entries" => entries, "pay_rate_before" => pay_rate.to_d.to_s("F"), **placed)
    end

    # A job already on the paycheck pays its own saved rate, not the one staff
    # approved.
    def saved_rate_error(item, entries)
      return unless item

      entries.map(&:stringify_keys).each do |entry|
        saved = item.wage_rate_hours.find { |job| job_key(job) == job_key(entry) }
        next if saved.nil? || saved["rate"].to_d == entry["rate"].to_d

        return "#{item.employee.full_name}’s paycheck pays the #{entry["label"]} job #{format("$%.2f", saved["rate"])}, but its rate for this payday is #{format("$%.2f", entry["rate"])}. " \
          "In the payroll worksheet, choose Edit for them, then Save & Recalculate, and open this review again. Or choose “Don’t apply this change” and enter these hours in the worksheet after the import."
      end
      nil
    end

    # The saved paycheck has exactly these hours, at this job and rate, and
    # pays the cents staff approved.
    def paid?(item, entry)
      return false unless on(item)

      jobs = item.wage_rate_hours.select { |job| job["pto_hours"].to_d.nonzero? }
      saved = jobs.map { |job| [ job_key(job), job["rate"].to_d ] }
      saved = [ [ job_key(entry.stringify_keys), item.pay_rate.to_d ] ] if item.wage_rate_hours.empty?
      saved == [ [ job_key(entry.stringify_keys), entry[:rate].to_d ] ] && item.pto_hours.to_d == entry[:hours].to_d &&
        item.payroll_item_earnings.select { |line| line.category == "pto" }.sum(0.to_d, &:amount) == entry[:amount].to_d
    end

    # A paycheck that exists only because of this paid time off, unchanged
    # since. Recorded once the import has calculated it.
    def record_only_reason!(item)
      evidence = on(item)
      return unless evidence

      item.update_columns(custom_columns_data: item.custom_columns_data.merge(KEY => evidence.merge(
        "only_reason" => PayrollSubmissions::ExtraHoursPaycheck.fingerprint(without(item))
      )))
    end

    def only_reason?(item)
      evidence = on(item)
      evidence.present? && evidence["only_reason"].present? &&
        evidence["only_reason"] == PayrollSubmissions::ExtraHoursPaycheck.fingerprint(without(item)) &&
        PayrollSubmissions::ExtraHoursPaycheck.children_empty?(item, except: :payroll_item_earnings) &&
        item.payroll_item_earnings.all? { |line| line.category == "pto" }
    end

    # pto: PTO hours. jobs: worked hours on time-off jobs, by label.
    def already_there(name, pto, jobs: {})
      where = jobs.any? ? " (#{[ ("#{ExtraHoursPolicy.format_hours(pto)} PTO hours" if pto.positive?), TimeOffJobs.named(jobs) ].compact.to_sentence})" : ""
      fix = jobs.any? ? "In the payroll worksheet, choose Edit for them, set those hours to 0 and save, or pick another job for the file’s hours. Then open this review again." : CLEAR
      "#{name}’s paycheck already has #{ExtraHoursPolicy.format_hours(pto + jobs.values.sum(0.to_d))} hours of paid time off that staff or a file put there#{where}. " \
        "To keep them, choose “Don’t apply this change”. To use the client’s hours: #{fix}"
    end

    # A person's pay rate for one job can change mid-period and payroll then
    # reprices the hours, so the job alone says where they are.
    def job_key(entry)
      entry["employee_wage_rate_id"].presence&.to_s || "label:#{entry['label']}"
    end

    class << self
      private

      # Paid time off, with who owns it. Stamped, so track! can tell a file
      # that wrote the same record again from staff changing the hours.
      def write!(item, details)
        item.custom_columns_data = item.custom_columns_data.to_h.merge(KEY => record(item).slice("sent").merge(details, "written_at" => Time.current.iso8601(6)))
      end

      # The total or its job changed, or worked hours beside the client's moved
      # from one job to another: somebody reworked the paycheck by hand.
      def edited?(item, saved)
        jobs = item.wage_rate_hours
        before = Array(saved["wage_rate_hours"])
        saved_total = [ item.attribute_in_database("pto_hours").to_d, before.sum(0.to_d) { |job| job["pto_hours"].to_d } ].max
        return true if saved_total != total(item)
        return false if saved_total.zero?
        rates = [ item.attribute_in_database("pay_rate"), item.pay_rate ]
        elsewhere = if jobs.empty? || before.empty?
          paid_at(before, rates.first, %w[pto_hours]) != paid_at(jobs, rates.last, %w[pto_hours])
        else
          on_jobs(before, %w[pto_hours]) != on_jobs(jobs, %w[pto_hours])
        end
        elsewhere || (on(item).present? && moved?(before, jobs, rates))
      end

      # Hours without a job are known by their rate.
      def moved?(before, now, rates)
        worked = HOURS - %w[pto_hours]
        before, now = if before.empty? || now.empty?
          [ paid_at(before, rates.first, worked), paid_at(now, rates.last, worked) ]
        else
          [ before, now ].map { |jobs| on_jobs(jobs, worked).keys }
        end
        (before - now).any? && (now - before).any?
      end

      def on_jobs(jobs, fields)
        jobs.group_by { |job| job_key(job) }.transform_values { |rows| rows.sum(0.to_d) { |job| fields.sum(0.to_d) { |field| job[field].to_d } } }.select { |_job, hours| hours.positive? }
      end

      # The rates that pay these hours.
      def paid_at(jobs, pay_rate, fields)
        jobs.empty? ? [ pay_rate.to_d ] : jobs.select { |job| fields.any? { |field| job[field].to_d.positive? } }.map { |job| job["rate"].to_d }.uniq
      end

      # Adds hours of paid time off at each entry's rate: as one total when the
      # paycheck's own rate pays them, otherwise under their job. Returns what
      # take_off! needs to undo it.
      def place!(item, entries)
        jobs = item.wage_rate_hours
        split = jobs.empty? && entries.any? { |entry| entry["rate"].to_d != item.pay_rate.to_d }
        split_saved_hours = split && worked?(item)
        jobs = [ job_for_saved_hours(item) ] if split_saved_hours
        created = []
        if jobs.any? || split
          entries.each do |entry|
            same = jobs.select { |row| job_key(row) == job_key(entry) }
            job = same.find { |row| row["source_bucket_key"] == entry["source_bucket_key"] && row["rate"].to_d == entry["rate"].to_d } || same.first
            unless job
              job = new_job(item, entry)
              jobs << job
              created << job_key(job)
            end
            job["pto_hours"] = (job["pto_hours"].to_d + entry["hours"].to_d).to_f
          end
          item.wage_rate_hours = jobs
        end
        item.pto_hours = item.pto_hours.to_d + entries.sum(0.to_d) { |entry| entry["hours"].to_d }
        { "created_jobs" => created, "split_saved_hours" => split_saved_hours }
      end

      def new_job(item, entry)
        rate = item.employee.wage_rates_on(item.pay_period.end_date).find { |candidate| candidate.id.to_s == entry["employee_wage_rate_id"].to_s }
        { "employee_wage_rate_id" => entry["employee_wage_rate_id"], "label" => entry["label"], "rate" => entry["rate"].to_f,
          **HOURS.index_with { 0.0 }, "is_primary" => rate ? rate.is_primary : true, "active" => true }
      end

      def worked?(item)
        [ item.hours_worked, item.overtime_hours, item.holiday_hours ].any? { |hours| hours.to_d.nonzero? }
      end

      # The person's job with exactly this rate.
      def job_at(item, rate)
        same = item.employee.wage_rates_on(item.pay_period.end_date).select { |candidate| candidate.rate == rate.to_d }
        job = same.find(&:is_primary) || same.min_by(&:id)
        job && { "employee_wage_rate_id" => job.id, "label" => job.label, "rate" => job.rate.to_f, "is_primary" => job.is_primary }
      end

      # Payroll pays hours without a job at the paycheck's own rate. Name the
      # job with exactly that rate, so adding a second job changes no pay.
      def job_for_saved_hours(item)
        job = job_at(item, item.pay_rate)
        raise ArgumentError, "#{item.employee.full_name}’s worked hours aren’t saved under a job, so paid time off at another rate can’t be added. Choose the job for their worked hours in the payroll worksheet, then open this review again." unless job

        job.merge("regular_hours" => item.hours_worked.to_f, "overtime_hours" => item.overtime_hours.to_f,
          "holiday_hours" => item.holiday_hours.to_f, "pto_hours" => 0.0, "active" => true)
      end

      def check_rates!(item, entries)
        choices = PayrollSubmissions::PaidLeaveRate.for(item.employee, item.pay_period)
        raise ArgumentError, choices.error if choices.error

        entries.each do |entry|
          option = choices.find(entry["employee_wage_rate_id"])
          next if option && option[:rate].to_d == entry["rate"].to_d

          raise ArgumentError, "#{item.employee.full_name}’s pay rate changed since their paid time off was approved. #{CLEAR}"
        end
      end

      def take_off_jobs!(item, evidence)
        jobs = item.wage_rate_hours
        shown = jobs.find { |job| job["is_primary"] } || jobs.first
        jobs.each { |job| job["pto_hours"] = 0.0 }
        jobs.reject! { |job| evidence["created_jobs"].to_a.include?(job_key(job)) && HOURS.all? { |field| job[field].to_d.zero? } }
        before = evidence["pay_rate_before"].to_d
        if jobs.empty?
          item.pay_rate = before
          item.clear_wage_rate_hours!
        elsif evidence["split_saved_hours"] && jobs.one?
          # Worked hours keep the rate their job has now.
          item.pay_rate = jobs.first["rate"].to_d
          item.clear_wage_rate_hours!
        else
          # Recalculating shows a job's rate beside the hours; put back the
          # rate from before this added a job, unless that rate changed since.
          item.pay_rate = before if shown["rate"].to_d == item.pay_rate.to_d && jobs.any? { |job| job["rate"].to_d == before }
          item.wage_rate_hours = jobs
        end
      end
    end
  end
end
