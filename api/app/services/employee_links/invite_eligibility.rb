# frozen_string_literal: true

module EmployeeLinks
  # Separates employee-app activation identity prerequisites (DOB, 9-digit SSN,
  # valid personal email) from the full Ready-to-pay checklist (§6.6, §12 Q3).
  #
  # Everyone first needs what sign-up checks (identity_blocker).
  #
  # Today (Milestone 4), readiness_gate_enforced employees must complete the
  # full Ready-to-pay checklist before receiving an employee-app invite. Keeping
  # activation_prerequisites separate lets Milestone 5 W-4 self-onboarding toggle
  # invite eligibility to DOB + SSN + email in one place without rewriting Invite.
  class InviteEligibility
    INCOMPLETE_READINESS_MESSAGE = "Finish this employee's Pay setup checklist before inviting them to the employee app."
    BUSINESS_EIN_MESSAGE = "Add the business's 9-digit EIN before inviting this contractor to the employee app. " \
      "A business signs up with its EIN."

    PrerequisiteResult = Data.define(:eligible, :missing) do
      def eligible?
        eligible
      end
    end

    # What sign-up checks, plus an email: a person's date of birth and 9-digit
    # SSN, or a business contractor's 9-digit EIN (Verify).
    def self.activation_prerequisites(employee)
      missing = []
      if employee.business_contractor?
        missing << "ein" unless employee.contractor_ein.to_s.gsub(/\D/, "").length == 9
      else
        dob = employee.date_of_birth
        missing << "date_of_birth" unless dob.present? && dob.year >= 1900 && dob < PayrollBusinessClock.today
        missing << "ssn" unless employee.valid_filing_ssn?
      end
      missing << "email" unless EmployeeLinks.email_format?(employee.email)

      PrerequisiteResult.new(eligible: missing.empty?, missing: missing)
    end

    # The same rule as blocker: with full readiness, exactly whether the
    # invite would go through; without it, the sign-up details plus, under
    # the readiness gate, an email (Milestone 5 self-onboarding).
    def self.eligible?(employee, require_full_readiness: true)
      return blocker(employee).nil? if require_full_readiness
      return false if identity_blocker(employee)

      !employee.readiness_gate_enforced? || activation_prerequisites(employee).eligible?
    end

    # Why this person can't be invited yet, as one plain sentence, or nil.
    # The invite (check!) and the rollout's "needs info" list both use it, so
    # the count of people ready to invite is exactly who an invite accepts.
    #
    # Sign-up (Verify) checks who someone is before anything else, so an
    # invite it could never accept is refused here first, for everyone:
    # a person needs a date of birth and a 9-digit SSN, a business contractor
    # its 9-digit EIN. Employees under the readiness gate then also need the
    # full Ready-to-pay checklist.
    #
    # readiness: a precomputed EmployeeReadinessEvaluator result, for callers
    # that check many people at once.
    def self.blocker(employee, readiness: nil)
      identity_blocker(employee) || readiness_blocker(employee, readiness)
    end

    def self.check!(employee, require_full_readiness: true)
      reason = identity_blocker(employee)
      raise Error, reason if reason
      return unless employee.readiness_gate_enforced?
      return if eligible?(employee, require_full_readiness: require_full_readiness)

      if require_full_readiness
        raise Error, INCOMPLETE_READINESS_MESSAGE
      else
        missing = activation_prerequisites(employee).missing.map { |field| field.tr("_", " ") }.join(", ")
        raise Error, "Add #{missing} before inviting this employee to the employee app."
      end
    end

    # Contractors use the employee app like employees (Leon, Dec 22 2026).
    # A business contractor signs up with its EIN (Verify); everyone else
    # with date of birth and SSN last 4.
    def self.identity_blocker(employee)
      if employee.business_contractor?
        return activation_prerequisites(employee).missing.include?("ein") ? BUSINESS_EIN_MESSAGE : nil
      end

      missing = activation_prerequisites(employee).missing - [ "email" ]
      return if missing.empty?

      labels = missing.map { |field| { "date_of_birth" => "a date of birth", "ssn" => "a 9-digit SSN" }.fetch(field) }
      "Add #{labels.to_sentence} before inviting this #{employee.contractor? ? 'contractor' : 'employee'} to the employee app."
    end

    def self.readiness_blocker(employee, readiness)
      return unless employee.readiness_gate_enforced?

      ready = readiness ? readiness.ready? : EmployeeReadinessEvaluator.ready?(employee)
      INCOMPLETE_READINESS_MESSAGE unless ready
    end
  end
end
