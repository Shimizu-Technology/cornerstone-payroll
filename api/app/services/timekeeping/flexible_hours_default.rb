# frozen_string_literal: true

module Timekeeping
  # Whether a worker with no schedule starts out with Flexible hours.
  #
  # Without it, every shift outside a scheduled one is unscheduled work that a
  # manager must review. At a company that runs without schedules that is every
  # shift, so nothing ordinary could ever approve itself. Such a company's new
  # and converted workers start with Flexible hours; anyone can still be
  # changed by hand, and an assignment already saved is never touched.
  #
  # A company that requires a scheduled shift, or uses schedules at all, keeps
  # the review: there, no schedule usually means one was forgotten.
  module FlexibleHoursDefault
    # A shift on the schedule board this recently, or ahead, means schedules are in use.
    RECENT_DAYS = 28

    module_function

    # For a worker set up by hand.
    def for_company?(company, on: PayrollBusinessClock.today)
      schedules_optional?(company) && !TimekeepingScheduledShift.scheduled.where(company_id: company.id)
        .where(work_date: (on - RECENT_DAYS)..).exists?
    end

    # The saved rule counts even while clock rules are switched off, so turning
    # them on later never finds workers set up more loosely than it allows.
    def schedules_optional?(company)
      !TimekeepingClockRule.where(company_id: company.id, schedule_required: true).exists? &&
        !TimekeepingSchedule.active.where(company_id: company.id).exists?
    end
  end
end
