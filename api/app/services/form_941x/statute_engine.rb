# frozen_string_literal: true

module Form941x
  # Form 941-X statutory clocks, refund cap, and interest-free underreporting.
  #
  # - 26 USC 6513(c): a timely quarterly return and tax paid early are deemed
  #   filed and paid on April 15 of the following year. That date is fixed;
  #   26 USC 7503 weekend and holiday relief applies only to the resulting
  #   expiration dates (StatutoryCalendar).
  # - 26 USC 6511(a)/(b)(2): a refund claim is timely within 3 years of filing
  #   or 2 years of payment; the cap is tax paid within the 3-year (or 2-year)
  #   lookback before the claim. Rev. Rul. 66-118 keeps the lookback anchored
  #   to the unshifted deadline when a claim is filed on a 7503-shifted day.
  # - 26 USC 6511(c): a verified consent agreement governs the cap only inside
  #   its execution-to-expiration window.
  # - 26 CFR 31.6413(a)-2(d)(2): no Adjustment of a paid overpayment within 90
  #   days of the controlling refund statute expiration.
  # - 26 CFR 31.6205-1(a)(6), (b)(2): underreported tax is interest-free only
  #   with an open assessment period, timely filing by the discovery due date,
  #   full payment by filing, and no statutory exclusion.
  #
  # Pure: callers pass every fact, and nothing here reads the database.
  # Blocking reasons stop review and ready-to-file; adjustment blocking
  # reasons rule the Adjustment process out; CPA review reasons route the
  # correction to manual handling.
  class StatuteEngine
    ADJUSTMENT_WINDOW_DAYS = 90
    POSTMARK_PROOF_TYPES = %w[
      usps_postmark certified_registered_mail irs_designated_pds electronic_submission_timestamp
    ].freeze
    POSTMARK_TEXT_KEYS = %w[proof_type postmark_date carrier_or_channel tracking_or_receipt_reference].freeze
    # qualifying_postmark_proof also carries the lookback-allocation flag, the
    # one statute fact without a column of its own.
    POSTMARK_FLAG_KEYS = %w[relies_on_section_7502 non_standard_postmark_dispute multi_payment_partial_lookback].freeze
    POSTMARK_KEYS = (POSTMARK_TEXT_KEYS + POSTMARK_FLAG_KEYS).freeze
    INTEREST_FREE_EXCLUSIONS = {
      "irs_notice_and_demand" => "IRS notice and demand for the tax",
      "irs_examination" => "Issue raised in an IRS examination of a prior return period",
      "knowing_underreporting" => "knowing underreporting of the tax",
      "irc_7436_worker_classification" => "IRC section 7436 worker classification determination"
    }.freeze
    CAP_BASIS_LABELS = {
      "active_section_6511c_consent" => "the active section 6511(c) consent agreement",
      "section_6511b2_three_year_lookback" => "the section 6511(b)(2) 3-year lookback",
      "section_6511b2_two_year_lookback" => "the section 6511(b)(2) 2-year lookback",
      "unpaid_abatement_not_applicable" => "no cap (unpaid tax abatement)",
      "expired" => "an expired refund statute",
      "manual_cpa_review" => "manual CPA review"
    }.freeze
    PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE = "IRS rules prohibit applying a paired Form 941-X Claim credit to pay the " \
      "Adjustment balance due; remit full payment independently by the filing date for interest-free treatment."
    PAIRED_CLAIM_CREDIT_REFERENCE_PATTERN = /
      \b(?:
        paired[\s_-]*claim |
        claim[\s_-]*(?:credit|refund|offset|sibling) |
        overpayment[\s_-]*(?:credit|offset) |
        credit[\s_-]*from[\s_-]*(?:paired[\s_-]*)?claim |
        offset[\s_-]*(?:by|with|from)[\s_-]*(?:paired[\s_-]*)?claim
      )\b
    /ix

    Result = Struct.new(
      :effective_filing_date, :filing_date_basis, :deemed_filing_date, :original_filed_on, :base_filing_date,
      :base_payment_date, :three_year_expires_on, :two_year_payment_expires_on, :consent_assessment_expires_on,
      :consent_refund_expires_on, :refund_statute_expires_on, :assessment_statute_expires_on, :remaining_refund_days,
      :paid_recovery, :adjustment_blocked_90_day, :refund_statute_expired, :unpaid_abatement_exempt,
      :consent_verified, :consent_active, :governing_cap_basis, :lookback_start_date, :holiday_lookback_applied,
      :requested_refund, :recoverable_cap, :cap_exceeded, :section_7502_proof_required, :section_7502_proof_valid,
      :discovery_due_date, :timely_by_discovery_due_date, :interest_free_eligible, :interest_free_checks,
      :paired_claim_credit_prohibited, :paired_claim_credit_notice,
      :blocking_reasons, :adjustment_blocking_reasons, :warnings, :manual_cpa_review_reasons,
      keyword_init: true
    ) do
      def manual_cpa_review_required
        manual_cpa_review_reasons.any?
      end

      # Dates the correction row stores whenever it is saved or re-checked.
      def persisted_dates
        to_h.slice(:three_year_expires_on, :two_year_payment_expires_on, :refund_statute_expires_on,
          :assessment_statute_expires_on)
      end

      def payload
        to_h.except(:base_filing_date, :base_payment_date).to_h do |key, value|
          [ key, value.is_a?(Date) ? value.iso8601 : value ]
        end.merge(
          requested_refund: requested_refund && Calculator.format_money(requested_refund),
          recoverable_cap: recoverable_cap && Calculator.format_money(recoverable_cap),
          manual_cpa_review_required: manual_cpa_review_required
        )
      end
    end

    def self.parse_date(value)
      return value if value.is_a?(Date)
      return nil if value.blank?

      Date.iso8601(value.to_s)
    rescue Date::Error
      nil
    end

    def self.paired_claim_credit_reference?(value)
      text = value.to_s.strip
      return false if text.empty?

      PAIRED_CLAIM_CREDIT_REFERENCE_PATTERN.match?(text)
    end

    def self.normalize_postmark_proof(raw)
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
      hash = hash.stringify_keys.slice(*POSTMARK_KEYS)
      flags = POSTMARK_FLAG_KEYS.to_h { |key| [ key, ActiveModel::Type::Boolean.new.cast(hash[key]) == true ] }.select { |_, on| on }
      texts = POSTMARK_TEXT_KEYS.to_h { |key| [ key, hash[key].to_s.strip.presence ] }.compact
      texts.merge(flags)
    end

    # Original filing date: the in-app original's submission date (ChST) or
    # the external original's recorded date, own or inherited from the
    # earlier quarter correction whose source this one relies on.
    def self.original_filed_on(correction)
      source = correction.original_source_fingerprint ? correction : BaselineResolver.new(correction).inherited_source
      return nil unless source

      if source.original_filing_record_id.present?
        record = source.original_filing_record
        return nil unless record && record.company_id == correction.company_id &&
          record.filing_type == "federal_941" && record.tax_year == correction.tax_year && record.quarter == correction.quarter

        submitted = record.submitted_at
        submitted && PayrollBusinessClock.date_for(submitted)
      else
        parse_date(source.external_original_reference.to_h["original_filed_on"])
      end
    end

    def self.for(correction, total_tax_correction: correction.total_tax_correction, claim_bar_errors: [],
      today: PayrollBusinessClock.today, actual_filing_date: nil)
      new(
        tax_year: correction.tax_year,
        quarter: correction.quarter,
        process_type: correction.process_type,
        overreporting_recovery_kind: correction.overreporting_recovery_kind,
        total_tax_correction: total_tax_correction,
        original_filed_on: original_filed_on(correction),
        expected_filing_date: correction.expected_filing_date,
        actual_filing_date: actual_filing_date,
        overpayment_paid_on: correction.overpayment_paid_on,
        lookback_eligible_payment_total: correction.lookback_eligible_payment_total,
        underpayment_paid_on: correction.underpayment_paid_on,
        underpayment_payment_reference: correction.underpayment_payment_reference,
        interest_free_exclusion_reason: correction.interest_free_exclusion_reason,
        discovery_date: correction.discovery_date,
        postmark_proof: correction.qualifying_postmark_proof,
        has_statute_consent_agreement: correction.has_statute_consent_agreement,
        consent_executed_on: correction.consent_executed_on,
        consent_assessment_expires_on: correction.consent_assessment_expires_on,
        consent_refund_expires_on: correction.consent_refund_expires_on,
        statute_extension_authority: correction.statute_extension_authority,
        statute_extension_document_present: correction.statute_extension_document_id.present?,
        statute_extension_recoverable_cap: correction.statute_extension_recoverable_cap,
        claim_bar_errors: claim_bar_errors,
        paired_with_claim: correction.paired_with_claim?,
        today: today
      )
    end

    def initialize(tax_year:, quarter:, process_type:, total_tax_correction:, original_filed_on:, today:,
      overreporting_recovery_kind: nil, expected_filing_date: nil, actual_filing_date: nil, overpayment_paid_on: nil,
      lookback_eligible_payment_total: nil, underpayment_paid_on: nil, underpayment_payment_reference: nil,
      interest_free_exclusion_reason: nil, discovery_date: nil, postmark_proof: nil, has_statute_consent_agreement: false,
      consent_executed_on: nil, consent_assessment_expires_on: nil, consent_refund_expires_on: nil,
      statute_extension_authority: nil, statute_extension_document_present: false, statute_extension_recoverable_cap: nil,
      claim_bar_errors: [], paired_with_claim: false)
      @tax_year = tax_year.to_i
      @quarter = quarter.to_i
      @process_type = process_type.to_s
      @recovery_kind = overreporting_recovery_kind.presence
      @total = Calculator.money(total_tax_correction)
      @original_filed_on = self.class.parse_date(original_filed_on)
      @today = today
      @expected_filing_date = self.class.parse_date(expected_filing_date)
      @actual_filing_date = self.class.parse_date(actual_filing_date)
      @overpayment_paid_on = self.class.parse_date(overpayment_paid_on)
      @lookback_total = lookback_eligible_payment_total.nil? ? nil : Calculator.money(lookback_eligible_payment_total)
      @underpayment_paid_on = self.class.parse_date(underpayment_paid_on)
      @underpayment_reference = underpayment_payment_reference.to_s.strip.presence
      @exclusion = interest_free_exclusion_reason.presence
      @discovery_date = self.class.parse_date(discovery_date)
      @proof = self.class.normalize_postmark_proof(postmark_proof || {})
      @consent = ActiveModel::Type::Boolean.new.cast(has_statute_consent_agreement) == true
      @consent_executed_on = self.class.parse_date(consent_executed_on)
      @consent_assessment_expires_on = self.class.parse_date(consent_assessment_expires_on)
      @consent_refund_expires_on = self.class.parse_date(consent_refund_expires_on)
      @statute_extension_authority = statute_extension_authority.to_s.strip.presence
      @statute_extension_document_present = statute_extension_document_present
      @consent_cap = statute_extension_recoverable_cap.nil? ? nil : Calculator.money(statute_extension_recoverable_cap)
      @claim_bar_errors = Array(claim_bar_errors)
      @paired_with_claim = ActiveModel::Type::Boolean.new.cast(paired_with_claim) == true
    end

    def call
      @blocking = []
      @adjustment_blocking = []
      @warnings = []
      @cpa = []
      @result = Result.new(
        interest_free_checks: [],
        holiday_lookback_applied: false,
        cap_exceeded: false,
        paired_claim_credit_prohibited: false,
        paired_claim_credit_notice: nil
      )

      resolve_filing_date!
      compute_clocks!
      compute_consent!
      compute_controlling_dates!
      check_postmark_proof!
      evaluate_paid_recovery!
      evaluate_interest_free!

      @result.blocking_reasons = @blocking.uniq
      @result.adjustment_blocking_reasons = @adjustment_blocking.uniq
      @result.warnings = @warnings.uniq
      @result.manual_cpa_review_reasons = @cpa.uniq
      @result
    end

    private

    def deemed_date
      @deemed_date ||= Date.new(@tax_year + 1, 4, 15)
    end

    def overreported?
      Form941xCorrection::OVERREPORTED_PROCESS_TYPES.include?(@process_type)
    end

    def underreported?
      @process_type == "underreported"
    end

    # Paid tax recovered by refund or credit. A $0.00 Adjustment recovers
    # nothing and an unpaid abatement is not a refund, so neither runs on
    # the 6511 clocks.
    def paid_recovery?
      overreported? && @total.negative? && @recovery_kind != "unpaid_abatement"
    end

    def relies_on_section_7502?
      @proof["relies_on_section_7502"] == true
    end

    def postmark_date
      @postmark_date ||= self.class.parse_date(@proof["postmark_date"])
    end

    # The date every gate measures: the 7502 postmark when timeliness rests
    # on mailing, otherwise the recorded actual filing date (at submission),
    # otherwise the planned filing date, otherwise today (ChST).
    def resolve_filing_date!
      if relies_on_section_7502? && postmark_date
        @result.effective_filing_date = postmark_date
        @result.filing_date_basis = "section_7502_postmark"
      elsif @actual_filing_date
        @result.effective_filing_date = @actual_filing_date
        @result.filing_date_basis = "actual_filing_date"
      elsif @expected_filing_date
        @result.effective_filing_date = @expected_filing_date
        @result.filing_date_basis = "expected_filing_date"
        if @expected_filing_date < @today
          @blocking << "The expected filing date #{@expected_filing_date.iso8601} has passed. Update it to the date you will " \
            "file, or record section 7502 mailing proof, so the statute checks use the real filing date."
        end
      else
        @result.effective_filing_date = @today
        @result.filing_date_basis = "current_chst_date"
      end
    end

    def effective_date
      @result.effective_filing_date
    end

    def payment_after_filing?
      @overpayment_paid_on.present? && @overpayment_paid_on > effective_date
    end

    def compute_clocks!
      @result.deemed_filing_date = deemed_date
      @result.original_filed_on = @original_filed_on
      unless @original_filed_on
        @blocking << "Record when the original Form 941 was filed (link the accepted original or attach the external " \
          "original with its filing date) so the statute clocks can be computed."
      end

      @base_filing_date = [ deemed_date, @original_filed_on ].compact.max
      @raw_three_year = @base_filing_date >> 36
      @result.base_filing_date = @base_filing_date
      @result.three_year_expires_on = StatutoryCalendar.next_business_day(@raw_three_year)

      return unless paid_recovery? && @overpayment_paid_on

      if payment_after_filing?
        @blocking << "Overpayment payment date (#{@overpayment_paid_on.iso8601}) cannot be after the effective filing " \
          "date (#{effective_date.iso8601})."
        return
      end

      @base_payment_date = [ deemed_date, @overpayment_paid_on ].max
      @raw_two_year = @base_payment_date >> 24
      @result.base_payment_date = @base_payment_date
      @result.two_year_payment_expires_on = StatutoryCalendar.next_business_day(@raw_two_year)
    end

    def compute_consent!
      @result.consent_verified = false
      @result.consent_active = false
      return unless @consent

      @raw_consent_assessment = @consent_assessment_expires_on
      @raw_consent_refund = @consent_refund_expires_on
      @shifted_consent_assessment = @raw_consent_assessment && StatutoryCalendar.next_business_day(@raw_consent_assessment)
      @shifted_consent_refund = @raw_consent_refund && StatutoryCalendar.next_business_day(@raw_consent_refund)
      @result.consent_assessment_expires_on = @shifted_consent_assessment
      @result.consent_refund_expires_on = @shifted_consent_refund
      missing = []
      missing << "the extension authority (for example, the signed consent form)" unless @statute_extension_authority
      missing << "the date the consent was executed" unless @consent_executed_on
      missing << "the agreed assessment expiration date" unless @raw_consent_assessment
      missing << "the refund claim expiration date" unless @raw_consent_refund
      missing << "the signed consent agreement file under Proof" unless @statute_extension_document_present
      if missing.any?
        @blocking << "Section 6511(c) consent agreement: add #{missing.to_sentence}."
        return
      end

      unless consent_dates_ordered?
        @blocking << "Section 6511(c) consent agreement dates are out of order: the consent must be executed on or before " \
          "the agreed assessment expiration, and the refund claim expiration cannot be earlier than it."
        return
      end

      @result.consent_verified = true
      if @raw_consent_refund < (@raw_consent_assessment >> 6)
        @warnings << "Section 6511(c)(1): the refund claim period normally runs 6 months past the agreed assessment " \
          "expiration (#{(@raw_consent_assessment >> 6).iso8601}). Confirm the consent's refund date."
      end
      if @consent_executed_on > @result.three_year_expires_on
        @cpa << "The section 6511(c) consent was executed after the ordinary assessment period expired " \
          "(#{@result.three_year_expires_on.iso8601}); confirm an earlier extension was in force. Route to manual CPA review."
      end
      @result.consent_active = consent_in_force? && effective_date <= @shifted_consent_refund
    end

    def consent_dates_ordered?
      @consent_executed_on <= @raw_consent_assessment && @raw_consent_refund >= @raw_consent_assessment
    end

    # A consent extends the clocks only once executed by the filing date.
    def consent_in_force?
      @result.consent_verified && @consent_executed_on <= effective_date
    end

    def compute_controlling_dates!
      in_force = consent_in_force?
      @result.assessment_statute_expires_on = [
        @result.three_year_expires_on, (@shifted_consent_assessment if in_force)
      ].compact.max
      @result.unpaid_abatement_exempt = overreported? && @recovery_kind == "unpaid_abatement"
      @result.paid_recovery = paid_recovery?
      return unless paid_recovery?

      @result.refund_statute_expires_on = [
        @result.three_year_expires_on, @result.two_year_payment_expires_on, (@shifted_consent_refund if in_force)
      ].compact.max
      @result.remaining_refund_days = (@result.refund_statute_expires_on - effective_date).to_i
      @result.refund_statute_expired = @result.remaining_refund_days.negative?
      @result.adjustment_blocked_90_day = @result.remaining_refund_days <= ADJUSTMENT_WINDOW_DAYS
    end

    # 26 USC 7502: a mailed return is timely on its postmark date only with
    # qualifying proof. Proof is also needed when the filing date sits on a
    # 7503-shifted deadline, where timeliness rests on the exact filing date.
    def check_postmark_proof!
      boundaries = holiday_boundary_deadlines
      required = relies_on_section_7502? || boundaries.any?
      @result.section_7502_proof_required = required
      @result.section_7502_proof_valid = postmark_proof_complete?
      if @proof["non_standard_postmark_dispute"]
        @cpa << "The section 7502 postmark is non-standard or disputed; route to manual CPA review."
      end
      return unless required && !@result.section_7502_proof_valid

      reason = if relies_on_section_7502?
        "timeliness relies on the mailing date"
      else
        "the filing date falls on the 7503-shifted #{boundaries.to_sentence}"
      end
      @blocking << "Section 7502 timely-mailing proof is required because #{reason}. Add the proof type, the postmark or " \
        "submission date (not in the future and not after the filing date), the carrier or channel, and the tracking or " \
        "receipt reference."
    end

    def postmark_proof_complete?
      return false unless POSTMARK_PROOF_TYPES.include?(@proof["proof_type"])
      return false unless postmark_date && postmark_date <= @today && postmark_date <= effective_date

      @proof["carrier_or_channel"].present? && @proof["tracking_or_receipt_reference"].present?
    end

    # Governing deadlines whose weekend or holiday shift the filing date relies on.
    def holiday_boundary_deadlines
      candidates = {}
      candidates["3-year deadline"] = [ @raw_three_year, @result.three_year_expires_on ] if paid_recovery? || underreported?
      candidates["2-year payment deadline"] = [ @raw_two_year, @result.two_year_payment_expires_on ] if paid_recovery? && @raw_two_year
      if paid_recovery? && consent_in_force? && @raw_consent_refund
        candidates["section 6511(c) consent refund deadline"] = [ @raw_consent_refund, @shifted_consent_refund ]
      end
      if underreported? && consent_in_force? && @raw_consent_assessment
        candidates["section 6511(c) consent assessment deadline"] = [ @raw_consent_assessment, @shifted_consent_assessment ]
      end
      candidates["discovery due date"] = [ raw_discovery_due_date, discovery_due_date ] if underreported? && @discovery_date
      candidates.select { |_, (raw, shifted)| boundary_shifted?(raw, shifted) }.keys
    end

    def boundary_shifted?(raw, shifted)
      raw && shifted && raw != shifted && effective_date > raw && effective_date <= shifted
    end

    def evaluate_paid_recovery!
      if @result.unpaid_abatement_exempt
        @result.governing_cap_basis = "unpaid_abatement_not_applicable"
        return
      end
      return unless paid_recovery?

      @result.requested_refund = @total.abs
      adjustment_gate!
      governing_cap!
      return unless @result.recoverable_cap && @result.governing_cap_basis != "expired"

      @result.cap_exceeded = @result.requested_refund > @result.recoverable_cap
      return unless @result.cap_exceeded

      @blocking << "Line 27 asks to recover #{money(@result.requested_refund)}, more than the " \
        "#{money(@result.recoverable_cap)} recoverable under #{CAP_BASIS_LABELS.fetch(@result.governing_cap_basis)}. " \
        "Reduce the correction to the cap or route it to manual CPA review."
    end

    # 26 CFR 31.6413(a)-2(d)(2), measured on the controlling refund statute.
    def adjustment_gate!
      expires = @result.refund_statute_expires_on.iso8601
      days = @result.remaining_refund_days
      if @result.refund_statute_expired
        @blocking << "The refund statute for this paid tax expired on #{expires}, #{-days} " \
          "#{'day'.pluralize(-days)} before the filing date. Neither an Adjustment nor a Claim can recover it unless a " \
          "verified section 6511(c) consent extends the deadline."
        @adjustment_blocking << "The refund statute expired on #{expires}, so an Adjustment cannot recover this paid tax."
      elsif @result.adjustment_blocked_90_day
        message = "Only #{days} #{'day'.pluralize(days)} remain before the controlling refund statute expires on " \
          "#{expires} (the latest of the 3-year, 2-year payment, and active consent dates). 26 CFR " \
          "31.6413(a)-2(d)(2) bars an Adjustment within 90 days of that date; file an overreported Claim instead."
        if @claim_bar_errors.any?
          message += " The Claim process is also blocked for this correction (#{@claim_bar_errors.join(' ')}), so " \
            "neither process is available: split the withheld-tax lines out or route to manual CPA review."
        end
        @adjustment_blocking << message
        if @process_type == "overreported_claim"
          @warnings << "Claim required: #{days} #{'day'.pluralize(days)} remain before the refund statute expires on " \
            "#{expires}, inside the 90-day Adjustment bar."
        end
      end
    end

    def governing_cap!
      if @recovery_kind == "mixed_or_uncertain"
        @result.governing_cap_basis = "manual_cpa_review"
        @cpa << Calculator::MIXED_RECOVERY_REASON
      elsif @result.consent_active
        consent_cap!
      elsif effective_date <= @result.three_year_expires_on
        lookback_cap!("section_6511b2_three_year_lookback", effective_date << 36, @raw_three_year, @base_filing_date)
      elsif @result.two_year_payment_expires_on && effective_date <= @result.two_year_payment_expires_on
        lookback_cap!("section_6511b2_two_year_lookback", effective_date << 24, @raw_two_year, @base_payment_date)
      else
        @result.governing_cap_basis = "expired"
        @result.recoverable_cap = BigDecimal("0")
      end
    end

    # 26 CFR 301.6511(c)-1: inside the consent's active window its verified
    # cap governs, even while the ordinary window is also open.
    def consent_cap!
      @result.governing_cap_basis = "active_section_6511c_consent"
      if @consent_cap
        @result.recoverable_cap = @consent_cap
      else
        @cpa << "The filing date is inside the active section 6511(c) consent window, but no verified recoverable cap " \
          "under the consent was entered. Route to manual CPA review for sign-off."
      end
    end

    # Rev. Rul. 66-118: a claim filed on the 7503-shifted day after an
    # unshifted deadline keeps the lookback measured from that deadline, so
    # the payment anchoring the clock is never dropped by the shift.
    def lookback_cap!(basis, ordinary_start, raw_deadline, anchor)
      @result.governing_cap_basis = basis
      start = ordinary_start
      if raw_deadline && effective_date > raw_deadline && anchor < start
        start = anchor
        @result.holiday_lookback_applied = true
      end
      @result.lookback_start_date = start
      @result.recoverable_cap = eligible_payment_amount(start)
    end

    # Tax paid early counts on the deemed April 15 payment date.
    def eligible_payment_amount(start)
      return BigDecimal("0") if payment_after_filing?

      if @proof["multi_payment_partial_lookback"]
        @cpa << "Payments for this overpayment straddle the lookback start (#{start.iso8601}); the in-window allocation " \
          "needs manual CPA review."
        return @lookback_total
      end

      paid_on = @base_payment_date
      if paid_on && paid_on < start
        if @lookback_total
          @warnings << "The latest payment (counted on #{paid_on.iso8601}) is before the lookback start #{start.iso8601}, " \
            "so no payment is recoverable under the lookback."
        end
        return BigDecimal("0")
      end

      if paid_on.nil? && @lookback_total.nil?
        @blocking << "Enter the date the overpaid tax was paid and the verified lookback-eligible tax payment total paid " \
          "within the §6511(b)(2) lookback window before marking this paid-tax recovery ready."
        return nil
      end
      if @lookback_total.nil?
        @blocking << "Enter the verified lookback-eligible tax payment total paid within the §6511(b)(2) lookback window " \
          "before marking this paid-tax recovery ready."
        return nil
      end

      @lookback_total
    end

    def raw_discovery_due_date
      return nil unless @discovery_date

      quarter_end_month = (((@discovery_date.month - 1) / 3) + 1) * 3
      following = Date.new(@discovery_date.year, quarter_end_month, 1) >> 1
      Date.new(following.year, following.month, -1)
    end

    def discovery_due_date
      raw = raw_discovery_due_date
      raw && StatutoryCalendar.next_business_day(raw)
    end

    def evaluate_interest_free!
      return unless underreported?

      if @paired_with_claim
        @result.paired_claim_credit_prohibited = true
        @result.paired_claim_credit_notice = PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE
        @warnings << PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE
      end

      due = discovery_due_date
      @result.discovery_due_date = due
      checks = [ open_assessment_check, timely_filing_check(due), payment_check, exclusion_check ]
      @result.interest_free_checks = checks
      @result.timely_by_discovery_due_date = checks[1][:status] == "pass"
      @result.interest_free_eligible = checks.all? { |check| check[:status] == "pass" }
      return if @result.interest_free_eligible

      @warnings << interest_free_warning(checks, due)
    end

    def interest_free_warning(checks, due)
      failed_keys = checks.select { |item| item[:status] == "fail" }.map { |item| item[:key] }
      if failed_keys == [ "full_payment_by_filing" ] && due
        "This underreported correction is timely filed, but full payment is not recorded by filing " \
          "(26 CFR 31.6205-1(b)(2)); statutory interest accrues from the adjusted return due date (#{due.iso8601}) " \
          "until paid. See the interest-free checks."
      else
        "This underreported correction is not interest-free (26 CFR 31.6205-1); statutory interest may accrue depending " \
          "on which requirement failed. See the interest-free checks."
      end
    end

    def open_assessment_check
      expires = @result.assessment_statute_expires_on
      if effective_date <= expires
        check("open_assessment_period", true, "The assessment period is open through #{expires.iso8601}.")
      else
        @cpa << "The assessment period expired on #{expires.iso8601}; reporting underreported tax after it expires " \
          "needs manual CPA review."
        check("open_assessment_period", false, "The assessment period expired on #{expires.iso8601}, before the filing date.")
      end
    end

    def timely_filing_check(due)
      return check("timely_by_discovery_due_date", false, "Enter the date the error was discovered.") unless due

      if effective_date > due
        check("timely_by_discovery_due_date", false,
          "Filed #{effective_date.iso8601}, after the discovery due date #{due.iso8601} (the last day of the month after " \
          "the quarter the error was discovered, moved to the next business day).")
      elsif relies_on_section_7502? && !@result.section_7502_proof_valid
        check("timely_by_discovery_due_date", false,
          "Timely filing relies on the mailing date, but the section 7502 proof is incomplete.")
      elsif boundary_shifted?(raw_discovery_due_date, due) && !@result.section_7502_proof_valid
        check("timely_by_discovery_due_date", false,
          "Filing on the 7503-shifted discovery due date #{due.iso8601} requires qualifying section 7502 proof.")
      else
        check("timely_by_discovery_due_date", true, "Filed by the discovery due date #{due.iso8601}.")
      end
    end

    # Never satisfied by a paired Claim's credit: the tax itself must be paid.
    def payment_check
      if @underpayment_paid_on.nil?
        message = "No full payment of the underreported tax is recorded. A credit from a paired Claim does not count as payment."
        message = "#{message} #{PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE}" if @paired_with_claim
        check("full_payment_by_filing", false, message)
      elsif @underpayment_paid_on > effective_date
        check("full_payment_by_filing", false,
          "Paid #{@underpayment_paid_on.iso8601}, after the filing date #{effective_date.iso8601}: late payment is not interest-free.")
      elsif @underpayment_reference.nil?
        message = "Add the payment reference (for example, the EFTPS acknowledgment number)."
        message = "#{message} #{PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE}" if @paired_with_claim
        check("full_payment_by_filing", false, message)
      elsif self.class.paired_claim_credit_reference?(@underpayment_reference)
        check("full_payment_by_filing", false,
          "The payment reference cannot cite a paired Claim credit or refund. #{PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE}")
      else
        check("full_payment_by_filing", true, "Paid in full on #{@underpayment_paid_on.iso8601}, by the filing date.")
      end
    end

    def exclusion_check
      return check("no_statutory_exclusion", true, "No statutory exclusion applies.") unless @exclusion

      label = INTEREST_FREE_EXCLUSIONS.fetch(@exclusion, @exclusion.humanize(capitalize: false))
      @cpa << "Interest-free treatment is excluded (#{label}); route to manual CPA review."
      check("no_statutory_exclusion", false, "Excluded: #{label}.")
    end

    def check(key, passed, message)
      { key: key, status: passed ? "pass" : "fail", message: message }
    end

    def money(value)
      ActiveSupport::NumberHelper.number_to_currency(value)
    end
  end
end
