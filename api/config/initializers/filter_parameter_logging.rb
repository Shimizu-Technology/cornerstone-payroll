# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
#
# Taxpayer IDs are matched by exact name: a W-9's `tin` (the year-end
# checklist's "add as a new contractor") and a contractor's `contractor_ein`.
# A partial `:tin` would also hide unrelated keys such as "settings".
# The first pattern covers parsed parameters, whose keys are the leaf names.
# The second covers the query string in the request-start log line, which
# Rails filters key by key as written in the URL: bracketed
# (`payee[contractor][tin]`) or URL-encoded (`payee%5Bcontractor%5D%5Btin%5D`).
# Staff note bodies and hide reasons may accidentally contain rejected SSNs or
# account numbers. Filter nested note params (dot-joined paths for parsed JSON
# and form bodies, plus bracketed query-string keys) without hiding unrelated
# `body` or `reason` keys on other endpoints.
# Tax clients' spouse details, business names and refund bank numbers use
# exact names too (#971).
# Email recipients: `cc`, `bcc`, `recipients` and `reply_to` hold addresses
# wherever they appear. A bare `to` or `from` is a date range on report and
# list endpoints, so those are filtered only inside an email provider
# payload's `data` (Resend's webhook; that endpoint also masks its whole body).
#
# Personal details, compensation figures, emergency contacts, Form 500/941 and
# Form 941-X tax figures and proof (worksheet lines, IRS-applied deltas, notice
# references, original-return confirmation numbers, statute-extension
# authority and recoverable cap, section 7502 mailing proof, payment
# references, lookback payment totals), and tax IDs use exact leaf names
# (plus bracketed/URL-encoded query-string forms). Generic `name`, `rate`, and `amount` are path-scoped to
# PII/compensation containers so non-PII debugging values (`department.name`,
# `company.name`, `tax_config.rate`, `invoice.amount`, `company_name`,
# `department_name`, `settings`) stay readable in request logs.
#
# W-2c corrections: whole Previously Reported / Correct / delta box payloads
# (wages, Box 12 codes, names, suffix), recorded baseline adjustments (sent
# as a top-level `values` hash), and staff free text are filtered; the box
# payload keys also filter Active Record SQL binds for those JSONB columns.
# External original references, confirmation numbers, the Guam DRT W-2cGU
# tracking payload, and void / attestation notes are filtered by exact name.
# A bare `reference` stays readable on other endpoints, so any parameter
# value shaped like an SSN (123-45-6789, 123 45 6789, or exactly nine digits
# on their own) is masked whatever its key, including one the API refused.
# Query-string values reach the filter still percent-encoded, so they are
# decoded before matching (`123%2D45%2D6789`). A nine-digit JSON number is
# masked too, except under ID, count, version, year, sequence, timestamp,
# and cents keys.
SENSITIVE_EXACT_PARAM_NAMES = %w[
  pin pin_confirmation
  tin contractor_ein ein company_ein employer_ein fein tax_id employer_identification_number
  phone phone_number mobile_phone work_phone home_phone contact_phone main_phone sign_in_phone_e164
  address address_line1 address_line2 ssa_address_line1 ssa_address_line2 street street_address mailing_address
  company_address company_address_line1 company_address_line2 company_city company_state company_zip
  city zip zip_code postal_code
  first_name middle_name last_name name_suffix full_name legal_name preferred_name
  line1_name line2_business_name line5_address line6_city line6_zip line7_account_numbers signer_title
  employee_name employee_search payee_name contact_name filing_contact_name
  pay_rate hourly_rate salary base_salary annual_salary salary_override salary_overrides
  gross_pay adjusted_gross net_pay regular_pay overtime_pay holiday_pay pto_pay sick_pay
  bonus bonuses commission tips tip_amount reported_tips tips_paid_out service_charge_wages
  non_taxable_pay qualified_overtime_compensation
  reimbursement deduction_amount original_amount default_amount default_percentage payment_amount
  loan_payment loan_payments loan_deduction loan_deductions named_loan_payments current_balance amount_applied
  additional_withholding additional_withholding_override withholding
  withholding_tax_adjustment withholding_tax_override
  income_tax_withholding_on_wages tax_withholding_30_percent corporate_estimated_tax
  income_tax_withholding_1099 total_guam_withholding total_taxes_dollars total_taxes_cents
  pretax_deductions after_tax_deductions employee_taxes federal_income_tax
  social_security_tax medicare_tax employer_taxes employer_contributions total_payroll_cost
  line5a_ss_wages line5a_ss_combined_tax line5b_ss_tips line5b_ss_tips_combined_tax
  line5c_medicare_wages line5c_medicare_combined_tax line5d_add_medicare_wages
  line5d_add_medicare_tax line5e_total_ss_medicare line6_total_taxes_before_adj
  line7_adj_fractions_cents line10_total_taxes_after_adj line12_total_after_credits
  starting_balance opening_balance loan_amount wages ytd_gross ytd_net
  tax_amount allowances w4_dependent_credit w4_step4a_other_income w4_step4b_deductions
  w4_original_location w4_change_reason w4_source_reference
  original_filename storage_key
  retirement_rate roth_retirement_rate employer_retirement_match_rate employer_roth_match_rate
  traditional_rate traditional_amount roth_rate roth_amount eligible_compensation
  employer_match_rate employer_match_deferral_cap_rate employer_match_period_cap
  employer_match_annual_cap employer_match_ytd_before_system
  prior_year_fica_wages external_traditional_deferrals external_roth_deferrals
  eligible_compensation_before_system employer_additions_before_system non_roth_after_tax_before_system
  percentage
  relationship emergency_contact emergency_contacts emergency_contact_name
  emergency_contact_phone emergency_contact_relationship
  routing_number account_number bank_account bank_name bank_address iban
  bank_routing_number bank_account_number spouse_name spouse_dob dob business_name
  compliance
  correction_reason reason_summary reference_or_note proof_reference
  confirmation_number provider_label attestation_note void_reason
  form_8508_waiver exception_proof_reference
  drt_sibling_tracking ssa_external_original_reference drt_external_original_reference
  line_values verified_applied_deltas irs_disposition_metadata part4_explanation
  amended_schedule_b part2_certifications cawr_w2_certification line_43_protective_claim_explanation
  unpaid_assessment_reference prior_claim_reference irs_impermissible_notice_reference distinct_overpayment_note
  statute_extension_authority external_original_reference
  qualifying_postmark_proof tracking_or_receipt_reference underpayment_payment_reference lookback_eligible_payment_total
  statute_extension_recoverable_cap
  irs_disposition_reference disposition_reference
  mef_submission_id reject_codes mef_rejection
  location latitude longitude accuracy_meters
].freeze

# A separated SSN needs only non-digit boundaries (`ref123-45-6789`). For a
# bare nine-digit run, letters count as boundaries too so hex digests and
# UUIDs stay readable.
SSN_SHAPED_PARAM_VALUE_PATTERN = /(?<!\d)\d{3}(?:[-\s+]|%20|%2D)\d{2}(?:[-\s+]|%20|%2D)\d{4}(?!\d)|(?<![0-9A-Za-z])\d{9}(?![0-9A-Za-z])/i
SSN_SHAPED_NUMBER_EXEMPT_KEY_PATTERN = /\A(?:id|.+_ids?|(?:.+_)?count|(?:lock_)?version|(?:tax_)?year|sequence_number|page|per_page|limit|offset|.+_at|.+_cents)\z/i

module SsnShapedParamFilter
  module_function

  def string?(value)
    return false unless value.is_a?(String)

    value.match?(SSN_SHAPED_PARAM_VALUE_PATTERN) || URI.decode_www_form_component(value).match?(SSN_SHAPED_PARAM_VALUE_PATTERN)
  rescue ArgumentError
    false
  end

  def number?(key, value)
    whole = value.is_a?(Integer) || (value.is_a?(Float) && value.finite? && value == value.floor)
    whole && value.abs.between?(100_000_000, 999_999_999) && !key.to_s.match?(SSN_SHAPED_NUMBER_EXEMPT_KEY_PATTERN)
  end

  # ParameterFilter blocks can only mutate strings in place, so a nine-digit
  # JSON number (`{"reference": 123456789}`) is masked after the other filters.
  module NumberMask
    private

    def value_for_key(key, value, full_parent_key = nil, original_params = nil)
      filtered = super
      SsnShapedParamFilter.number?(key, filtered) ? @mask : filtered
    end
  end
end
ActiveSupport::ParameterFilter.prepend(SsnShapedParamFilter::NumberMask)

# Upload forms send nested details as one JSON string (a client's payroll
# `changes`, a payroll history `payload`), so the names and pay inside have no
# key for the filters above to match. Mask any string that holds a JSON object,
# or a list of objects, lists or text, plain or percent-encoded. The quote or
# bracket after the opening one keeps tagged text ("[Payroll] ...") readable,
# because error reports run through these filters too.
JSON_STRING_GAP = '(?:\s|\+|%20|%0A|%0D|%09)*'
JSON_STRING_PARAM_PATTERN = /\A#{JSON_STRING_GAP}(?:(?:\{|%7B)#{JSON_STRING_GAP}(?:"|%22)|(?:\[|%5B)#{JSON_STRING_GAP}(?:[\[{"]|%5B|%7B|%22))/i

SENSITIVE_NAME_PARENTS = %w[
  user emergency_contact emergency_contacts help_contacts entries actor dependent dependents
].freeze

SENSITIVE_RATE_PARENTS = %w[
  employee_wage_rate wage_rates wage_rate_hours compensation_wage_rate_edits
  pay_rates items payroll_items
].freeze

SENSITIVE_AMOUNT_PARENTS = %w[
  custom_earnings custom_deductions payroll_adjustments payroll_field_entries
  default_custom_earnings default_payroll_adjustments employee_payroll_field
  daily_liabilities earnings_breakdown pretax_deduction_breakdown
  after_tax_deduction_breakdown employee_tax_breakdown employer_tax_breakdown
  employer_contribution_breakdown classifications
  pay_rates payroll_items employee_loan loan_payment loan_payments
  loan_transaction loan_transactions reviewed_changes legacy
].freeze

PARAM_BRACKET_OPEN = '(?:\[|%5B)'
PARAM_BRACKET_CLOSE = '(?:\]|%5D)'
PARAM_ARRAY_SEGMENTS = "(?:#{PARAM_BRACKET_OPEN}\\d*#{PARAM_BRACKET_CLOSE})*"

SENSITIVE_EXACT_PARAM_PATTERN = /\A(?:#{SENSITIVE_EXACT_PARAM_NAMES.join('|')})\z/i
SENSITIVE_BRACKETED_PARAM_PATTERN = /(?:\A(?:#{SENSITIVE_EXACT_PARAM_NAMES.join('|')})#{PARAM_BRACKET_OPEN}|#{PARAM_BRACKET_OPEN}(?:#{SENSITIVE_EXACT_PARAM_NAMES.join('|')})#{PARAM_BRACKET_CLOSE})/i

# Path-scoped patterns contain `\.` so ActiveSupport::ParameterFilter matches
# them against the dot-joined key path (for parsed JSON/form bodies, including
# numeric Rack array-index segments like `.0.`), while the bracketed siblings
# cover raw query strings in request-start logs (including `[]` and `[0]` array
# forms, plain or URL-encoded).
# Top-level `name` (flat emergency contact payloads) and top-level `amount`
# (employee loan record_payment / record_addition) are included via `\A...\z`
# inside the dot-containing regexes so nested non-PII fields (`department.name`,
# `company.name`, `tax_config.rate`, `invoice.amount`) stay readable.
SCOPED_SENSITIVE_NAME_PATH_PATTERN = /(?:\Aname\z|(?:\A|\.)(?:#{SENSITIVE_NAME_PARENTS.join('|')})(?:\.\d+)*\.name\z)/i
SCOPED_SENSITIVE_NAME_QUERY_PATTERN = /(?:(?:\A(?:#{SENSITIVE_NAME_PARENTS.join('|')})|#{PARAM_BRACKET_OPEN}(?:#{SENSITIVE_NAME_PARENTS.join('|')})#{PARAM_BRACKET_CLOSE})#{PARAM_ARRAY_SEGMENTS}#{PARAM_BRACKET_OPEN}name#{PARAM_BRACKET_CLOSE})/i

SCOPED_SENSITIVE_RATE_PATH_PATTERN = /(?:\A|\.)(?:#{SENSITIVE_RATE_PARENTS.join('|')})(?:\.\d+)*\.rate\z/i
SCOPED_SENSITIVE_RATE_QUERY_PATTERN = /(?:(?:\A(?:#{SENSITIVE_RATE_PARENTS.join('|')})|#{PARAM_BRACKET_OPEN}(?:#{SENSITIVE_RATE_PARENTS.join('|')})#{PARAM_BRACKET_CLOSE})#{PARAM_ARRAY_SEGMENTS}#{PARAM_BRACKET_OPEN}rate#{PARAM_BRACKET_CLOSE})/i

SCOPED_SENSITIVE_AMOUNT_PATH_PATTERN = /(?:\Aamount\z|(?:\A|\.)(?:#{SENSITIVE_AMOUNT_PARENTS.join('|')})(?:\.\d+)*\.amount\z)/i
SCOPED_SENSITIVE_AMOUNT_QUERY_PATTERN = /(?:(?:\A(?:#{SENSITIVE_AMOUNT_PARENTS.join('|')})|#{PARAM_BRACKET_OPEN}(?:#{SENSITIVE_AMOUNT_PARENTS.join('|')})#{PARAM_BRACKET_CLOSE})#{PARAM_ARRAY_SEGMENTS}#{PARAM_BRACKET_OPEN}amount#{PARAM_BRACKET_CLOSE})/i

Rails.application.config.filter_parameters += [
  :override_reason, :client_approval_disable_reason,
  # AIRE kiosk PIN carry-over: bcrypt digests, HMAC lookup hashes and the key.
  :pin_digest, :lookup_hash, :kiosk_pin_digest, :kiosk_pin_lookup_hash, :aire_legacy_pin_lookup_key,
  :passw, :email, :secret, :token, :ticket, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  :invite_nonce, :code, :state, :birth, :upload, :tin_fingerprint, :tin_encrypted, :review_notes, :w4_original_location, :w4_entries, :typed_name, :launch_grant, /\Afiles?\z/i,
  /\Anote\z/,
  # Tax staff time history imports send a whole export manifest and chunks of
  # up to 2,000 entries (hours, work dates, client ids and descriptions).
  /\A(?:chunk|manifest)\z/i,
  :before_values, :after_values, :delta_values, :baseline_adjustments, :suffix,
  /\Avalues\z|(?:\A|\.)baseline_adjustments?(?:\.\d+)*\.values\z/i,
  SENSITIVE_EXACT_PARAM_PATTERN,
  SENSITIVE_BRACKETED_PARAM_PATTERN,
  SCOPED_SENSITIVE_NAME_PATH_PATTERN,
  SCOPED_SENSITIVE_NAME_QUERY_PATTERN,
  SCOPED_SENSITIVE_RATE_PATH_PATTERN,
  SCOPED_SENSITIVE_RATE_QUERY_PATTERN,
  SCOPED_SENSITIVE_AMOUNT_PATH_PATTERN,
  SCOPED_SENSITIVE_AMOUNT_QUERY_PATTERN,
  /(?:\A|\.)letter\.(?:reference|adjustments)\z/i,
  /(?:\Aletter|#{PARAM_BRACKET_OPEN}letter#{PARAM_BRACKET_CLOSE})#{PARAM_BRACKET_OPEN}(?:reference|adjustments)#{PARAM_BRACKET_CLOSE}/i,
  # HR checklist and signed form upload requests send note/notes text directly. Let the field filters handle note hashes.
  ->(key, value) { value.replace("[FILTERED]") if (key.to_s.casecmp?("note") || key.to_s.casecmp?("notes")) && value.is_a?(String) },
  /\A(?:reason|confirmation)\z|(?:\A|\.)(?:employee_)?note(?:\.\d+)*\.(?:body|reason|hidden_reason)\z/i,
  /(?:(?:\A(?:employee_)?note|#{PARAM_BRACKET_OPEN}(?:employee_)?note#{PARAM_BRACKET_CLOSE})#{PARAM_ARRAY_SEGMENTS}#{PARAM_BRACKET_OPEN}(?:body|reason|hidden_reason)#{PARAM_BRACKET_CLOSE})/i,
  /\Apayroll_liability_obligation\.reason\z/i,
  /\Apayroll_liability_obligation#{PARAM_BRACKET_OPEN}reason#{PARAM_BRACKET_CLOSE}/i,
  /\A(?:cc|bcc|recipients|reply_to)\z/i,
  /(?:\A|\.)data\.(?:to|from|cc|bcc|recipients|reply_to)\z/i,
  ->(_key, value) { value.replace("[FILTERED]") if value.is_a?(String) && value.match?(JSON_STRING_PARAM_PATTERN) },
  ->(_key, value) { value.replace("[FILTERED]") if SsnShapedParamFilter.string?(value) }
]

# Form 941-X record_disposition takes IRS outcome proof as a top-level
# `reference` and `disposition_date`, names other endpoints use for values
# that stay readable. Rails::Rack::Logger writes the request-start line before
# any controller hook runs, so these filters are added by path ahead of it.
# Query-string keys are matched after URL-decoding, and every value sent in
# that endpoint's query string is masked whatever its (encoded) key.
class Form941xDispositionLogPrivacy
  PATH = %r{/form_941x_corrections/[^/]+/record_disposition\b}
  KEY = /\A(?:reference|disposition_date)\z/i
  FILTERS = [
    KEY,
    ->(key, value) { value.replace("[FILTERED]") if value.is_a?(String) && Rack::Utils.unescape(key.to_s).match?(KEY) }
  ].freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    if PATH.match?(Rack::Utils.unescape_path(env["PATH_INFO"].to_s))
      env["action_dispatch.parameter_filter"] = Array(env["action_dispatch.parameter_filter"]) + FILTERS + query_filters(env)
    end
    @app.call(env)
  end

  private

  def query_filters(env)
    keys = env["QUERY_STRING"].to_s.split(/[&;]/).filter_map { |part| part.split("=", 2).first.presence }
    return [] if keys.empty?

    keys = keys.to_set
    [ ->(key, value) { value.replace("[FILTERED]") if value.is_a?(String) && keys.include?(key.to_s) } ]
  end
end

Rails.application.config.middleware.insert_before Rails::Rack::Logger, Form941xDispositionLogPrivacy

# W-2c form_8508_waiver takes IRS waiver approval proof as top-level
# `reference` and `approved_on`, names other endpoints use for values
# that stay readable. Mirror Form941xDispositionLogPrivacy ahead of
# Rails::Rack::Logger so body parameters and query-string values on that
# endpoint are filtered without hiding bare `reference` elsewhere.
class W2cForm8508WaiverLogPrivacy
  PATH = %r{/w2c_correction_batches/[^/]+/form_8508_waiver\b}
  KEY = /\A(?:reference|approved_on)\z/i
  FILTERS = [
    KEY,
    ->(key, value) { value.replace("[FILTERED]") if value.is_a?(String) && Rack::Utils.unescape(key.to_s).match?(KEY) }
  ].freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    if PATH.match?(Rack::Utils.unescape_path(env["PATH_INFO"].to_s))
      env["action_dispatch.parameter_filter"] = Array(env["action_dispatch.parameter_filter"]) + FILTERS + query_filters(env)
    end
    @app.call(env)
  end

  private

  def query_filters(env)
    keys = env["QUERY_STRING"].to_s.split(/[&;]/).filter_map { |part| part.split("=", 2).first.presence }
    return [] if keys.empty?

    keys = keys.to_set
    [ ->(key, value) { value.replace("[FILTERED]") if value.is_a?(String) && keys.include?(key.to_s) } ]
  end
end

Rails.application.config.middleware.insert_before Rails::Rack::Logger, W2cForm8508WaiverLogPrivacy

# Tax Practice and Tax Client Portal requests carry taxpayer details under
# ordinary keys (a client search's `q`, CSV rows, notes, document names), so
# every string parameter value on those endpoints, body or query string, is
# masked in request logs (#971, #983). Public Personal Tax Intake (#987) sends
# a taxpayer's whole questionnaire (names, birth dates, bank numbers,
# dependents) anonymously, so it is masked too.
class TaxPracticeLogPrivacy
  PATH = %r{\A/api/v1/(?:tax_(?:practice|portal)|public/tax_intake)/}
  FILTERS = [ ->(_key, value) { value.replace("[FILTERED]") if value.is_a?(String) } ].freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    if PATH.match?(Rack::Utils.unescape_path(env["PATH_INFO"].to_s))
      env["action_dispatch.parameter_filter"] = Array(env["action_dispatch.parameter_filter"]) + FILTERS
    end
    @app.call(env)
  end
end

Rails.application.config.middleware.insert_before Rails::Rack::Logger, TaxPracticeLogPrivacy

# Public Website forms (#988) take visitor names, contact details, and free
# text that may hold an SSN or bank number until WebsiteSensitivePatternRedactor
# runs in the controller. Every string value on that endpoint, top-level,
# nested, or in the query string, is masked in request logs.
class WebsiteFormLogPrivacy
  FILTERS = [ ->(_key, value) { value.replace("[FILTERED]") if value.is_a?(String) } ].freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    if WebsiteFormBodyLimit.form_path?(env)
      env["action_dispatch.parameter_filter"] = Array(env["action_dispatch.parameter_filter"]) + FILTERS
    end
    @app.call(env)
  end
end

Rails.application.config.middleware.insert_before Rails::Rack::Logger, WebsiteFormLogPrivacy
