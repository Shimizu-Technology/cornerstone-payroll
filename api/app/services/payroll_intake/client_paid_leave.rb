# frozen_string_literal: true

module PayrollIntake
  # Vacation or other paid time off a client sent and staff approved, as it
  # sits on one paycheck: hours in pto_hours, never regular or overtime.
  #
  # It goes on last, on top of the paycheck's own hours and the client's extra
  # hours, and comes off first, so everything beneath it reads as if it was
  # never there. That is what keeps a second import, a new client answer or a
  # removal from adding it twice. It only goes on a paycheck with no other
  # paid time off (PTO hours, or worked hours on a time-off job).
  #
  # Once staff change these hours by hand they are staff's, and nothing here
  # touches them again. The record stays, marked "changed", so a later client
  # answer can tell staff what the client had sent.
  module ClientPaidLeave
    KEY = "client_paid_leave"
    # PTO hours the last Cornerstone hours workbook put on the paycheck, until
    # somebody changes them.
    FILE_KEY = "file_paid_time_off"
    HOURS = %w[regular_hours overtime_hours holiday_hours pto_hours].freeze
    CLEAR = "In the payroll worksheet, choose Edit for them, set PTO to 0 and save. Then open this review again."

    module_function

    # What the client's approved hours wrote, or nil when the paycheck has
    # none, or somebody changed its paid time off since.
    def on(item)
      evidence = record(item)
      return if evidence.nil? || evidence["changed"]
      return unless item.pto_hours.to_d == evidence["hours"].to_d && by_job(item.wage_rate_hours) == evidence["hours_by_job"].to_h.transform_values(&:to_d)

      evidence
    end

    # The same, kept after somebody changed the paycheck's paid time off.
    def record(item)
      evidence = item&.custom_columns_data.to_h[KEY]
      evidence if evidence.is_a?(Hash) && Array(evidence["entries"]).any?
    end

    # The hours in the client's last answer staff dealt with on this paycheck.
    def last_answer(item)
      evidence = record(item)
      (evidence["answered_hours"] || evidence["hours"]).to_d
    end

    # Staff confirmed the client's newer answer and that this paycheck, which
    # somebody changed, keeps its pay.
    def record_answer!(item, hours)
      item.update_columns(custom_columns_data: item.custom_columns_data.merge(KEY => record(item).merge("answered_hours" => hours)))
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

    # Why this paycheck can't have the client's hours changed on it: the jobs
    # or rates that have hours aren't the ones the last import left, so putting
    # them back could change worked pay. nil when nothing moved.
    def moved_error(item)
      evidence = on(item)
      return if evidence.nil? || evidence["layout"].nil? || evidence["layout"] == layout(item)

      "The jobs or rates on #{item.employee.full_name}’s paycheck changed after the client’s #{ExtraHoursPolicy.format_hours(evidence["hours"])} hours of paid time off were added, " \
        "so this import can’t change those hours. To leave the paycheck as it is, choose “Don’t apply this change”. To use the client’s new hours: #{CLEAR}"
    end

    # Takes the client's hours off and returns what was there, or nil. Hours
    # already on a time-off job are noted: staff confirmed those beside the
    # client's (TimeOffJobs.question), so putting the client's back is no
    # second payment.
    def take_off!(item)
      evidence = on(item)
      return unless evidence

      moved = moved_error(item).present?
      item.custom_columns_data = item.custom_columns_data.except(KEY)
      take_off_jobs!(item, evidence, moved: moved) if item.wage_rate_hours.any?
      item.pto_hours = 0
      evidence.merge("beside" => TimeOffJobs.on_paycheck(item))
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
      item.custom_columns_data = item.custom_columns_data.to_h.merge(KEY => {
        "submission_id" => submission_id, "revision" => revision, "employee_id" => item.employee_id,
        "hours" => hours.to_s("F"), "entries" => entries,
        "hours_by_job" => by_job(item.wage_rate_hours).transform_values { |value| value.to_s("F") },
        "pay_rate_before" => pay_rate.to_d.to_s("F"), "applied_at" => Time.current.iso8601(6), **placed
      })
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

    # Hours staff typed themselves, put back after a payroll file rewrote the
    # paycheck. They stay staff's.
    def put_typed_back!(item, hours:, jobs:)
      if jobs.any?
        place!(item, jobs.map { |job| job.slice("employee_wage_rate_id", "label", "rate").merge("hours" => job["pto_hours"]) })
      elsif item.wage_rate_hours.any?
        place!(item, [ job_for_saved_hours(item).slice("employee_wage_rate_id", "label", "rate").merge("hours" => hours) ])
      else
        item.pto_hours = hours
      end
    end

    # The hours on this paycheck are the workbook's own.
    def record_file_hours!(item)
      data = item.custom_columns_data.to_h.except(FILE_KEY)
      item.custom_columns_data = item.pto_hours.to_d.positive? ? data.merge(FILE_KEY => item.pto_hours.to_d.to_s("F")) : data
    end

    # Hours that neither the client nor the last workbook put on the paycheck.
    def typed(item)
      hours = total(without(item))
      from_file = item&.custom_columns_data.to_h[FILE_KEY]
      from_file.present? && from_file.to_d == hours ? 0.to_d : hours
    end

    # Puts back what take_off! returned.
    def put_back!(item, evidence)
      put_on!(item, entries: evidence["entries"], submission_id: evidence["submission_id"], revision: evidence["revision"], beside: evidence["beside"].to_h)
    end

    # Runs before every save. The import's own save records which jobs and
    # rates have hours, as calculated. After that, paid time off changed by
    # anything but an import review belongs to whoever changed it, even if the
    # total matches again later.
    def track_changes!(item)
      data = item.custom_columns_data.to_h
      return unless data.key?(KEY) || data.key?(FILE_KEY)

      before = item.attribute_in_database("custom_columns_data").to_h
      same_hours = item.pto_hours.to_d == item.attribute_in_database("pto_hours").to_d
      data = data.except(FILE_KEY) if !same_hours && before[FILE_KEY].present? && before[FILE_KEY] == data[FILE_KEY]
      if data[KEY].present?
        if before[KEY] != data[KEY]
          data = data.merge(KEY => data[KEY].merge("layout" => layout(item)))
        elsif !data[KEY]["changed"] && !(on(item) && same_hours)
          data = data.merge(KEY => data[KEY].merge("changed" => true))
        end
      end
      item.custom_columns_data = data unless data == item.custom_columns_data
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
      "#{name}’s paycheck already has #{ExtraHoursPolicy.format_hours(pto + jobs.values.sum(0.to_d))} hours of paid time off that the client’s changes didn’t add#{where}. " \
        "To keep them, choose “Don’t apply this change”. To use the client’s hours: #{fix}"
    end

    # The jobs with hours, and their rates.
    def layout(item)
      item.wage_rate_hours.reject { |job| HOURS.all? { |field| job[field].to_d.zero? } }
        .map { |job| [ job_key(job), job["rate"].to_d.to_s("F") ] }.uniq.sort
    end

    def by_job(entries)
      Array(entries).map(&:to_h).group_by { |entry| job_key(entry) }
        .transform_values { |list| list.sum(0.to_d) { |entry| entry["pto_hours"].to_d } }.reject { |_job, hours| hours.zero? }
    end

    # A person's pay rate for one job can change mid-period and payroll then
    # reprices the hours, so the job alone says where they are.
    def job_key(entry)
      entry["employee_wage_rate_id"].presence&.to_s || "label:#{entry['label']}"
    end

    class << self
      private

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
            job = jobs.find { |row| job_key(row) == job_key(entry) }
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

      # Payroll pays hours without a job at the paycheck's own rate. Name the
      # job with exactly that rate, so adding a second job changes no pay.
      def job_for_saved_hours(item)
        same = item.employee.wage_rates_on(item.pay_period.end_date).select { |rate| rate.rate == item.pay_rate.to_d }
        job = same.find(&:is_primary) || same.min_by(&:id)
        raise ArgumentError, "#{item.employee.full_name}’s worked hours aren’t saved under a job, so paid time off at another rate can’t be added. Choose the job for their worked hours in the payroll worksheet, then open this review again." unless job

        { "employee_wage_rate_id" => job.id, "label" => job.label, "rate" => job.rate.to_f,
          "regular_hours" => item.hours_worked.to_f, "overtime_hours" => item.overtime_hours.to_f,
          "holiday_hours" => item.holiday_hours.to_f, "pto_hours" => 0.0, "is_primary" => job.is_primary, "active" => true }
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

      # moved: the jobs or rates changed since, so only the PTO hours go.
      def take_off_jobs!(item, evidence, moved:)
        jobs = item.wage_rate_hours
        if moved
          item.wage_rate_hours = jobs.each { |job| job["pto_hours"] = 0.0 }
          return
        end
        shown = jobs.find { |job| job["is_primary"] } || jobs.first
        # Recalculating shows a job's rate beside the hours; put back the rate
        # from before this added a job.
        item.pay_rate = evidence["pay_rate_before"].to_d if evidence["pay_rate_before"].present? && shown["rate"].to_d == item.pay_rate.to_d
        jobs.each { |job| job["pto_hours"] = 0.0 }
        jobs.reject! { |job| evidence["created_jobs"].to_a.include?(job_key(job)) && HOURS.all? { |field| job[field].to_d.zero? } }
        if jobs.empty? || (evidence["split_saved_hours"] && jobs.one?)
          item.clear_wage_rate_hours!
        else
          item.wage_rate_hours = jobs
        end
      end
    end
  end
end
