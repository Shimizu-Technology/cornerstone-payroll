# frozen_string_literal: true

module OnboardingForms
  # What a W-4 invite asks for, and the words it uses (onboarding spec v6
  # §2.3; owner decision Dec 20).
  #
  # - please_complete: no valid election is in effect (Missing statuses).
  # - optional_update: an election is in effect. The worker may update it.
  # - redo_requested: the company asks everyone for a new form. An employee
  #   whose W-4 is in effect is still only asked: under 26 CFR
  #   31.3402(f)(4)-1(a) their certificate stays in effect until a new one
  #   does, so their current withholding continues if they don't.
  # - exempt_renewal: the employee's W-4 claims exempt, and that claim ends
  #   after the renewal deadline. Without a new W-4 the employer must withhold
  #   as if single (or married filing separately) with no other entries
  #   (26 CFR 31.3402(f)(4)-2(c)). "Stays the same" would be wrong here.
  #
  # None of these changes withholding.
  W4Request = Data.define(:wording, :form_year, :online_open, :exempt_deadline) do
    def self.for(wording, company:, exempt_deadline: nil)
      new(wording: wording, form_year: offered_year, online_open: online_open?(company), exempt_deadline: exempt_deadline)
    end

    def initialize(wording:, form_year:, online_open:, exempt_deadline: nil)
      super
    end

    # The newest W-4 edition offered today, if any. From Guam midnight on Jan 1
    # none is offered until the next year's edition is registered (#811).
    def self.offered_year(date = PayrollBusinessClock.today)
      W4FormEdition.offered_on(date).map(&:year).max
    end

    # Whether a signed-in employee can complete a W-4 in the app at this company.
    def self.online_open?(company)
      CompanyFeatures.for(company).employee_portal_feature?(:w4_requests) &&
        W4GoLiveGates.for(company).first_failure(W4GoLiveGates::SELF_SERVICE).nil?
    rescue StandardError => error
      Rails.logger.warn("[OnboardingForms::W4Request] online check failed for company #{company&.id}: #{error.class}")
      false
    end

    def form_name
      form_year ? "#{form_year} Form W-4" : "Form W-4"
    end

    # The form an exempt worker renews on: the edition for the year the
    # deadline falls in (a claim for 2026 ends Feb 2027 and is renewed on the
    # 2027 form), never the year offered today, which in December is still
    # the old one. No year when that edition isn't registered yet.
    def renewal_form_name
      year = exempt_deadline&.year
      year && W4FormEdition.for(year) ? "#{year} Form W-4" : "Form W-4"
    end

    def deadline_text
      exempt_deadline&.strftime("%B %-d, %Y") || "the renewal deadline"
    end

    def subject
      case wording
      when "please_complete" then "Please complete your Form W-4"
      when "exempt_renewal" then "Renew your exempt Form W-4 by #{deadline_text}"
      when "redo_requested" then "Please complete a new #{form_name}"
      else "You can update your Form W-4"
      end
    end

    def preheader
      case wording
      when "please_complete" then "Your employer needs your Form W-4."
      when "redo_requested" then "Your employer is asking everyone for a new Form W-4."
      when "exempt_renewal" then "Your exemption from federal income tax withholding ends after #{deadline_text}."
      else "If you don't update it, your current withholding stays the same."
      end
    end

    def paragraphs(employer)
      case wording
      when "please_complete"
        [ "#{employer} asks you to complete your Form W-4 so it withholds the right amount of federal income tax from your pay." ]
      when "redo_requested"
        [ "#{employer} is asking all employees to complete a new #{form_name}.",
          "If you don't complete a new one, your current withholding stays the same." ]
      when "exempt_renewal"
        [ "Your Form W-4 claiming exemption from federal income tax withholding ends after #{deadline_text}. " \
          "To stay exempt, complete a new #{renewal_form_name} claiming exempt by then.",
          "If you don't, starting after #{deadline_text} #{employer} must withhold federal income tax as if you were " \
          "single (or married filing separately) with no other adjustments, until you give a new Form W-4." ]
      else
        [ "#{employer} invites you to review your Form W-4 in its employee app. You can complete a new one if your situation has changed.",
          "If you don't, your current withholding stays the same." ]
      end
    end

    def after_sign_in_line
      return "The app opens your Form W-4 right after." if online_open

      "Online W-4 signing isn't open yet. Until it is, you can fill in a paper Form W-4 and give it to your employer."
    end

    def audit_value
      { form: "w4", wording: wording, form_year: form_year, online_open: online_open, exempt_deadline: exempt_deadline&.iso8601 }.compact
    end
  end
end
