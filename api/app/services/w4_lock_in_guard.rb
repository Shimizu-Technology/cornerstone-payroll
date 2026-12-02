# frozen_string_literal: true

# Shared by self-service and assisted signing. The final signature writer must
# call this while holding the company and worker locks.
class W4LockInGuard
  KEY = "hr.w4_digital"
  CODE = "w4_lock_in_decrease"
  DRAFT_MESSAGE = "A tax agency letter sets your withholding. You can only sign a W-4 that withholds more. Contact Cornerstone if you think this is wrong."

  class InvalidElection < StandardError; end
  class Decrease < InvalidElection
    def reason = "lock_in_decrease"
  end
  class FormPredatesRelease < InvalidElection
    def reason = "lock_in_release_requires_new_form"
  end

  def self.check!(employee:, values:, on: PayrollBusinessClock.today)
    return unless ModuleSwitch.on?(employee.company, KEY)

    letter = W4WithholdingLetterTimeline.new(employee).active_on(on)
    compare!(employee, values.to_h.symbolize_keys, on, letter) if letter
  end

  def self.check_payroll!(employee:, values:, on:)
    return unless ModuleSwitch.on?(employee.company, KEY)

    letter = W4WithholdingLetterTimeline.new(employee).governing_on(on)
    return unless letter

    values = values.to_h.symbolize_keys
    if letter.release?
      signed = values.fetch(:w4_signed_on).to_date
      received = values.fetch(:received_on).to_date
      if [ signed, received ].min < letter.effective_on
        raise FormPredatesRelease, "Ask the employee for a new W-4 signed and received on or after the release date."
      end
    else
      compare!(employee, values, on, letter)
    end
  end

  def self.compare!(employee, values, on, letter)
    if values[:withholding_exempt] ||
        W4WithholdingComparison.new(employee: employee, as_of: on).call(values, letter.election_values)["result"] != "more"
      raise Decrease, DRAFT_MESSAGE
    end
  end
  private_class_method :compare!
end
