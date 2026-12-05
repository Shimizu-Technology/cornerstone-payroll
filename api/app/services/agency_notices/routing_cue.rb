# frozen_string_literal: true

module AgencyNotices
  module RoutingCue
    WHITESPACE_PATTERN = /[\t\n\v\f\r \u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]+/u
    INCOME_TAX_OR_GRT_PATTERN = /(?<![\p{L}\p{Nd}_])(1040|1120(?:[- ]?s)?|1065|grt)(?![\p{L}\p{Nd}_])/iu
    PAYROLL_WITHHOLDING_PATTERN = /(?<![\p{L}\p{Nd}_])(withholding|w-?1|w-?2(?:gu|c)?|941(?:-?x)?|form ?500|swica|fica)(?![\p{L}\p{Nd}_])/iu

    SCOPE_CUE = "Log employer payroll notices here: IRS 941/940/FTD, SSA W-2/CAWR, Guam DRT W-1/Form 500/W-2GU/SWICA, " \
      "Guam DOL. Individual, business income-tax, and GRT notices stay in Cornerstone Tax under Notice Response. " \
      "Do not double-log single-scope notices; if one agency letter covers both payroll and income tax, log the " \
      "payroll portion here and the income-tax portion in Cornerstone Tax, cross-referencing the notice number in both."

    ROUTING_WARNING_MESSAGE = "This looks like an individual, business income-tax, or GRT notice. " \
      "Single-scope income-tax and GRT notices stay in Cornerstone Tax under Notice Response. " \
      "If one agency letter covers both payroll and income tax, you can still save the payroll portion here " \
      "and cross-reference the notice number in Cornerstone Tax."

    EASTERN_TIME_CUTOFF_MESSAGE = "U.S. Eastern Time cutoff applies — verify ChST deadline 14–15h ahead."

    module_function

    def routing_warning?(notice_code:, title:)
      combined = "#{notice_code} #{title}".gsub(WHITESPACE_PATTERN, " ")
      INCOME_TAX_OR_GRT_PATTERN.match?(combined) && !PAYROLL_WITHHOLDING_PATTERN.match?(combined)
    end

    def warning_message_for(notice_code:, title:)
      routing_warning?(notice_code: notice_code, title: title) ? ROUTING_WARNING_MESSAGE : nil
    end
  end
end
