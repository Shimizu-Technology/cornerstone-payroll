# frozen_string_literal: true

module PayrollIntake
  # Vacation or other paid time off a client sent and staff approved, as it
  # sits on one paycheck: hours in pto_hours, never regular or overtime.
  #
  # It goes on last, on top of the paycheck's own hours and the client's extra
  # hours, and comes off first, so everything beneath it reads as if it was
  # never there. That is what keeps a second import, a new client answer or a
  # removal from adding it twice. It only goes on a paycheck with no other
  # paid time off (PTO hours, or worked hours on a time-off job), so whatever
  # staff typed is never mixed in, paid twice or replaced; once
  # staff change these hours by hand they are staff's (release_changed!).
  module ClientPaidLeave
    KEY = "client_paid_leave"
    HOURS = %w[regular_hours overtime_hours holiday_hours pto_hours].freeze

    module_function

    # What the client's approved hours wrote, or nil when the paycheck has
    # none, or somebody changed its paid time off since.
    def on(item)
      evidence = item&.custom_columns_data.to_h[KEY]
      return unless evidence.is_a?(Hash) && Array(evidence["entries"]).any?
      return unless item.pto_hours.to_d == evidence["hours"].to_d && by_job(item.wage_rate_hours) == evidence["hours_by_job"].to_h.transform_values(&:to_d)

      evidence
    end

    # PTO hours on the paycheck, on the total or under a job.
    def total(item)
      return 0.to_d unless item

      [ item.pto_hours.to_d, item.wage_rate_hours.sum(0.to_d) { |entry| entry["pto_hours"].to_d } ].max
    end

    # The saved paycheck as it would be without the client's paid time off. A
    # separate copy, never saved.
    def without(item)
      return item unless item&.persisted? && item.custom_columns_data.to_h.key?(KEY)

      PayrollItem.find(item.id).tap { |copy| take_off!(copy) }
    end

    # Takes the client's hours off and returns what was there, or nil. Hours
    # already on a time-off job are noted: staff confirmed those beside the
    # client's (TimeOffJobs.question), so putting the client's back is no
    # second payment.
    def take_off!(item)
      evidence = on(item)
      item.custom_columns_data = item.custom_columns_data.except(KEY) if item.custom_columns_data.to_h.key?(KEY)
      return unless evidence

      take_off_jobs!(item, evidence) if item.wage_rate_hours.any?
      item.pto_hours = 0
      evidence.merge("beside" => TimeOffJobs.on_paycheck(item))
    end

    # entries: [{ change_index:, hours:, employee_wage_rate_id:, label:, rate: }]
    # beside: hours on time-off jobs staff already confirmed next to these.
    def put_on!(item, entries:, submission_id:, revision:, beside: {})
      entries = Array(entries).map { |entry| entry.to_h.deep_stringify_keys }
      return if entries.empty?

      name = item.employee.full_name
      jobs = TimeOffJobs.on_paycheck(item)
      jobs = {} if jobs.all? { |label, hours| hours <= beside.fetch(label, 0) }
      raise ArgumentError, already_there(name, total(item), jobs: jobs) if total(item).positive? || jobs.any?

      check_rates!(item, entries)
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

    # Puts back what take_off! returned.
    def put_back!(item, evidence)
      put_on!(item, entries: evidence["entries"], submission_id: evidence["submission_id"], revision: evidence["revision"], beside: evidence["beside"].to_h)
    end

    # Runs before every save. Paid time off changed by anything but an import
    # review belongs to whoever changed it, even if the total matches again
    # later.
    def release_changed!(item)
      return unless item.custom_columns_data.to_h.key?(KEY)

      data_before = item.attribute_in_database("custom_columns_data").to_h
      return unless data_before[KEY] == item.custom_columns_data[KEY]
      return if on(item) && item.pto_hours.to_d == item.attribute_in_database("pto_hours").to_d

      item.custom_columns_data = item.custom_columns_data.except(KEY)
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
      "#{name}’s paycheck already has #{ExtraHoursPolicy.format_hours(pto + jobs.values.sum(0.to_d))} hours of paid time off that the client’s changes didn’t add#{where}. " \
        "Check them in the payroll worksheet. To use the client’s hours instead, set those hours to 0 there and open this review again."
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

      def by_job(entries)
        Array(entries).map(&:to_h).group_by { |entry| job_key(entry) }
          .transform_values { |list| list.sum(0.to_d) { |entry| entry["pto_hours"].to_d } }.reject { |_job, hours| hours.zero? }
      end

      # A person's pay rate for one job can change mid-period and payroll then
      # reprices the hours, so the job alone says where they are.
      def job_key(entry)
        entry["employee_wage_rate_id"].presence&.to_s || "label:#{entry['label']}"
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

          raise ArgumentError, "#{item.employee.full_name}’s pay rate changed since their paid time off was approved. Open the client’s changes and review it again."
        end
      end

      def take_off_jobs!(item, evidence)
        jobs = item.wage_rate_hours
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
