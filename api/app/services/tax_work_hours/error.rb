# frozen_string_literal: true

module TaxWorkHours
  # A failure that is shown to the person who asked for the refresh. `code`
  # is stable for the UI; `message` is plain language and never includes the
  # secret, a signature, or a response body.
  class Error < StandardError
    NATIVE_CLOCK_MASTER = "native_clock_master"

    MESSAGES = {
      "not_connected" => "Cornerstone Tax isn't connected yet. Set CORNERSTONE_TAX_API_URL and PAYROLL_WORK_HOURS_SECRET on Payroll's server.",
      "unauthorized" => "Cornerstone Tax didn't accept Payroll's signature. Check that PAYROLL_WORK_HOURS_SECRET is the same on both apps and that both servers' clocks are right.",
      "tax_not_configured" => "Cornerstone Tax isn't sharing hours yet: PAYROLL_WORK_HOURS_SECRET isn't set on the Tax server.",
      "invalid_request" => "Cornerstone Tax couldn't read the date range Payroll asked for.",
      "network" => "Payroll couldn't reach Cornerstone Tax. Check the address and try again in a few minutes.",
      "server_error" => "Cornerstone Tax had a problem answering. Try again in a few minutes.",
      "bad_response" => "Cornerstone Tax sent hours in a format Payroll doesn't understand. Nothing was changed.",
      "module_not_entitled" => "Firm Operations is not in this organization's plan, so hours were not refreshed. Nothing was changed.",
      NATIVE_CLOCK_MASTER => "This organization now keeps its hours in Payroll, so hours are no longer refreshed from Cornerstone Tax. Nothing was changed."
    }.freeze

    # The client and task choices feed, same codes: wording that never talks
    # about hours or a date range, which that request doesn't have.
    CHOICES_MESSAGES = MESSAGES.merge(
      "tax_not_configured" => "Cornerstone Tax isn't sharing client and task choices yet: PAYROLL_WORK_HOURS_SECRET isn't set on the Tax server.",
      "invalid_request" => "Cornerstone Tax couldn't read Payroll's request for client and task choices.",
      "bad_response" => "Cornerstone Tax sent client and task choices in a format Payroll doesn't understand. Nothing was changed.",
      "module_not_entitled" => "Firm Operations is not in this organization's plan, so client and task choices were not refreshed. Nothing was changed.",
      NATIVE_CLOCK_MASTER => "This organization now keeps its client and task choices in Tax Practice, so they are no longer read from Cornerstone Tax. Nothing was changed."
    ).freeze

    attr_reader :code

    # subject: :hours (the work hours feed) or :choices (the work choices feed).
    def initialize(code, detail = nil, subject: :hours)
      @code = code
      message = (subject == :choices ? CHOICES_MESSAGES : MESSAGES).fetch(code)
      super(detail.present? ? "#{message} (#{detail})" : message)
    end
  end
end
