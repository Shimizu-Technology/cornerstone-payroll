# frozen_string_literal: true

# Shared by self-service and assisted signing. The final signature writer must
# call this while holding the company and worker locks.
class W4LockInGuard
  KEY = "hr.w4_digital"
  CODE = "w4_lock_in_decrease"
  DRAFT_MESSAGE = "A tax agency letter sets your withholding. You can only sign a W-4 that withholds more. Contact Cornerstone if you think this is wrong."

  class Decrease < StandardError; end

  def self.check!(employee:, values:, on: PayrollBusinessClock.today)
    return unless ModuleSwitch.on?(employee.company, KEY)

    letter = W4WithholdingLetterTimeline.new(employee).active_on(on)
    return unless letter

    values = values.to_h.symbolize_keys
    if values[:withholding_exempt] ||
        W4WithholdingComparison.new(employee: employee, as_of: on).call(values, letter.election_values)["result"] != "more"
      raise Decrease, DRAFT_MESSAGE
    end
  end
end
