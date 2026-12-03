# frozen_string_literal: true

# Single hook point where W4-5 (employee_withholding_letters) plugs in the
# server-side pre-sign lock-in decrease check before an employee signs Form W-4
# (self-service or in-person assisted).
#
# TODO(W4-5): Implement IRS/DRT lock-in comparison grid check here once
# employee_withholding_letters lands (DIGITAL_W4_PLAN_2026-12.md §3.6 step 5, §7).
# Until W4-5 is live and counsel wording (tracker item 12b) is approved,
# hr.w4_assisted_signing refuses all real companies unconditionally.
class W4PreSignLockInGuard
  class DecreaseBlocked < W4EmployeeEntries::Error
    DEFAULT_MESSAGE = "A tax agency letter sets your withholding. You can only sign a W-4 that withholds more. Contact Cornerstone if you think this is wrong."

    def initialize(message = DEFAULT_MESSAGE)
      super("w4_lock_in_decrease_blocked", message, status: :unprocessable_content)
    end
  end

  # Evaluates whether `entries` would claim exempt or reduce withholding relative
  # to an active tax agency lock-in letter on `as_of`. Raises DecreaseBlocked
  # when blocked; returns true otherwise.
  def self.check!(employee:, entries:, as_of: PayrollBusinessClock.today)
    # TODO(W4-5): Replace this no-op with the lock-in letter lookup and
    # Worksheet 1A wage-grid comparison for `employee` on `as_of`.
    _ = [ employee, entries, as_of ]
    true
  end
end
