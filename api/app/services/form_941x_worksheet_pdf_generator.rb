# frozen_string_literal: true

require "prawn"
require "prawn/table"

# Form941xWorksheetPdfGenerator
#
# Printable Guam-adjusted IRS Form 941-X preparation and review worksheet.
# Renders employer identity, original return & baseline status, Guam-adjusted
# Part 3 lines (Columns 1-4 and Line 23/27 total), statutory deadlines &
# interest-free/cap summary, Part 2 certifications & Line 3 CAWR / linked W-2c
# summary, Part 4 explanation (SSN-redacted), and either the full reconciled
# Amended Schedule B daily liability table (Months 1-3 + subtotals + quarter
# total) or a Schedule B disposition block explaining omission / CPA routing.
class Form941xWorksheetPdfGenerator
  include PdfFooter

  HEADER_COLOR = "194BAA"
  TEXT_DARK = "111827"
  TEXT_MUTED = "4B5563"
  BORDER_COLOR = "D1D5DB"
  HEADER_BG = "EFF6FF"
  ROW_ALT = "F9FAFB"
  WARN_BG = "FEF3C7"
  WARN_TEXT = "92400E"
  FINAL_STATUSES = %w[ready_to_file filed].freeze

  PROCESS_LABELS = {
    "underreported" => "Underreported tax (Adjustment process — Part 1 Line 1)",
    "overreported_adjustment" => "Overreported tax (Adjustment process — Part 1 Line 1)",
    "overreported_claim" => "Overreported tax (Claim process — Part 1 Line 2)"
  }.freeze

  PART2_LABELS = {
    "line_4a_repaid_or_reimbursed" => "Line 4a — Repaid or reimbursed each affected employee (with prior-year written statements)",
    "line_4b_employer_share_only" => "Line 4b — Overreported amounts are for the employer share only",
    "line_4c_not_withheld" => "Line 4c — Overreported tax was not withheld from employee wages (administrative reporting error only)",
    "line_5a_repaid_or_reimbursed" => "Line 5a — Repaid or reimbursed each affected employee (with prior-year written statements)",
    "line_5b_employee_consent_obtained" => "Line 5b — Obtained written consent from each affected employee to claim refund of employee share (with prior-year written statements)",
    "line_5c_employer_share_only" => "Line 5c — Overreported amounts are for the employer share only",
    "line_5d_not_withheld" => "Line 5d — Overreported tax was not withheld from employee wages (administrative reporting error only)",
    "near_expiration_protective_claim" => "Near-expiration protective Claim — Filed pending employee consent or repayment (see Part 4 / Line 43)"
  }.freeze

  CAWR_STATUS_LABELS = {
    "w2c_linked" => "Linked to W-2c correction batch",
    "w2_not_yet_filed" => "Forms W-2 not yet filed for this tax year",
    "w2_already_accurate" => "Already-filed Forms W-2 accurately reported employee wages and taxes",
    "w2c_filed_outside_app" => "Forms W-2c filed or prepared outside this application",
    "w2c_pending_preparation" => "Forms W-2c required and pending preparation"
  }.freeze

  def initialize(correction:)
    @correction = correction
    @readiness = Form941x::CorrectionService.readiness(correction)
    @result = @readiness.fetch(:result)
    @statute = @readiness.fetch(:statute)
    @schedule_b = @readiness.fetch(:schedule_b)
    @certifications = @readiness.fetch(:certifications)
  end

  def generate
    PdfUnicodeFont.ensure_printable!(correction.company.name, label: "Employer")

    pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: [ 36, 40, 50, 40 ])
    render_header(pdf)
    render_cpa_banner(pdf) if correction.manual_cpa_review_required?
    render_overview(pdf)
    render_part3_lines(pdf)
    render_statute_summary(pdf)
    render_part2_and_cawr(pdf)
    render_part4_explanation(pdf)
    render_schedule_b(pdf)

    apply_watermark(pdf)
    base_footer = "Form 941-X Worksheet — #{correction.company.name} — #{correction.label} — NOT AN IRS SUBSTITUTE FORM"
    render_with_footer(pdf, DemoPdfFooter.append(base_footer, demo: demo?), font_size: 7, height: demo? ? 26 : 16, top: demo? ? 30 : 26)
  end

  def filename
    slug = correction.company.name.to_s.gsub(/[^0-9A-Za-z]+/, "_").gsub(/\A_|_\z/, "").first(24).presence || "company"
    "form_941x_worksheet_#{slug}_#{correction.tax_year}_q#{correction.quarter}_#{correction.sequence_number}.pdf"
  end

  def draft?
    return true unless FINAL_STATUSES.include?(correction.status)
    return readiness.fetch(:blockers).any? || live_cpa_review_required? if correction.status == "ready_to_file"

    false
  end

  def live_cpa_review_required?
    Form941x::CorrectionService.cpa_review_reasons(result, statute, schedule_b).any?
  end

  def demo?
    correction.company.demo?
  end

  private

  attr_reader :correction, :readiness, :result, :statute, :schedule_b, :certifications

  def apply_watermark(pdf)
    if draft?
      PdfPreviewWatermark.apply(pdf, label: "DRAFT")
    elsif demo?
      PdfPreviewWatermark.apply(pdf, label: "DEMO")
    end
  end

  def render_header(pdf)
    pdf.font_size(9) { pdf.text "CORNERSTONE PAYROLL", style: :bold, color: HEADER_COLOR }
    pdf.move_down 3
    pdf.font_size(15) { pdf.text "Form 941-X Worksheet (Guam-Adjusted)", style: :bold, color: TEXT_DARK }
    pdf.move_down 2
    subtitle = "#{correction.company.name} · Q#{correction.quarter} #{correction.tax_year} · Sequence ##{correction.sequence_number}"
    subtitle = "[DEMO] #{subtitle}" if demo?
    pdf.font_size(10) { pdf.text subtitle, color: TEXT_MUTED }
    pdf.move_down 2
    pdf.font_size(8.5) do
      pdf.text "Worksheet — For Review & Filing Preparation (Not an IRS Substitute Form)", style: :bold, color: HEADER_COLOR
    end
    pdf.move_down 8
    pdf.stroke_color BORDER_COLOR
    pdf.stroke_horizontal_rule
    pdf.move_down 10
  end

  def render_cpa_banner(pdf)
    reasons = Array(correction.manual_cpa_review_reasons).map { |entry| redact(entry) }
    return if reasons.empty?

    pdf.fill_color WARN_BG
    pdf.fill_rectangle([ 0, pdf.cursor ], pdf.bounds.width, 18 + (reasons.size * 12))
    pdf.fill_color WARN_TEXT
    pdf.indent(8, 8) do
      pdf.move_down 5
      pdf.font_size(8.5) { pdf.text "Manual CPA Review Required", style: :bold }
      reasons.each { |reason| pdf.font_size(8) { pdf.text "• #{reason}" } }
    end
    pdf.fill_color TEXT_DARK
    pdf.move_down 10
  end

  def render_overview(pdf)
    section_title(pdf, "Employer & Return Summary")
    variant = Form941x::CorrectionService.original_form_variant(correction)
    variant_label = variant == "941_ss" ? "Form 941-SS" : "Form 941"
    baseline_text = if correction.baseline_verified_at.present?
      date = PayrollBusinessClock.date_for(correction.baseline_verified_at).iso8601
      by = correction.baseline_verified_by&.name
      stale = Form941x::BaselineResolver.new(correction).stale? ||
        Form941x::CorrectionService.baseline_source_changed?(correction)
      "Verified #{date}#{by ? " by #{by}" : ''}#{stale ? ' (STALE — re-verification required)' : ''}"
    else
      "Not verified"
    end

    rows = [
      [ "Employer", correction.company.name, "Employer EIN", format_ein(correction.company.ein) ],
      [ "Quarter / Tax Year", "Q#{correction.quarter} #{correction.tax_year}", "Sequence", "##{correction.sequence_number}" ],
      [ "Process Type", PROCESS_LABELS.fetch(correction.process_type, correction.process_type.humanize), "Amendment Track", correction.amendment_track.humanize ],
      [ "Status", correction.status.humanize, "IRS Disposition", correction.irs_disposition.humanize ],
      [ "Original Return", original_return_label, "Original Form Variant", variant_label ],
      [ "Column 2 Baseline", baseline_text, "Line 27 Tax Correction", signed_money(correction.total_tax_correction) ]
    ]
    if correction.correction_group_id.present?
      partner = correction.paired_941x_correction_id.present? ? Form941xCorrection.find_by(id: correction.paired_941x_correction_id, company_id: correction.company_id) : nil
      partner_text = partner ? "#{partner.label} (#{partner.amendment_track.humanize}, #{partner.status.humanize})" : "Unpaired (partner voided)"
      rows << [ "Paired Group ID", correction.correction_group_id, "Paired Sibling", partner_text ]
    end
    pdf.table(rows, width: pdf.bounds.width, column_widths: [ 105, 165, 110, pdf.bounds.width - 380 ],
      cell_style: { size: 8, padding: [ 3.5, 5 ], border_color: BORDER_COLOR, text_color: TEXT_DARK }) do |t|
      t.columns(0).font_style = :bold
      t.columns(0).background_color = ROW_ALT
      t.columns(2).font_style = :bold
      t.columns(2).background_color = ROW_ALT
    end
    pdf.move_down 12
  end

  def render_part3_lines(pdf)
    section_title(pdf, "Part 3 — Guam-Adjusted Corrected Lines")
    fit_note = if correction.includes_us_fit_withholding?
      "U.S. federal income tax withholding (Lines 6–7) opted in for this correction."
    else
      "Guam-adjusted: Form 941-X Lines 6–7 (U.S. federal income tax withholding) are skipped. " \
        "Correct Guam territorial withholding on the Guam W-1 / Form 500 track instead."
    end
    pdf.font_size(8) { pdf.text fit_note, color: TEXT_MUTED }
    pdf.move_down 4

    rows = [
      [ "Line", "Col 1 (Corrected)", "Col 2 (Prev. Reported)", "Col 3 (Difference)", "Col 4 (Tax Correction)" ].map do |text|
        { content: text, font_style: :bold, background_color: HEADER_BG }
      end
    ]

    stored_lines = correction.line_values.to_h.slice(*Form941x::Calculator::LINE_KEYS)
    stored_lines.values.sort_by { |line| line["line_number"].to_i }.each do |line|
      label = "Line #{line['line_number']}: #{line['label']}"
      if line["share_split"].present? && line["share_split"] != "both_shares"
        label += " (#{line['share_split'].humanize.downcase})"
      end
      label += " (wage-only)" if line["additional_medicare_wage_only"] == true
      rows << [
        label,
        money(line["corrected"]),
        money(line["previously_reported"]),
        signed_money(line["difference"]),
        signed_money(line["tax_correction"])
      ]
    end

    rows << [
      { content: "Line 23 / Line 27 Total Tax Correction", font_style: :bold, background_color: ROW_ALT },
      { content: "", background_color: ROW_ALT },
      { content: "", background_color: ROW_ALT },
      { content: "", background_color: ROW_ALT },
      { content: signed_money(correction.total_tax_correction), font_style: :bold, background_color: ROW_ALT }
    ]

    pdf.table(rows, width: pdf.bounds.width, header: true,
      column_widths: { 0 => 200, 1 => 82, 2 => 84, 3 => 82, 4 => pdf.bounds.width - 448 },
      cell_style: { size: 8, padding: [ 3.5, 5 ], border_color: BORDER_COLOR, text_color: TEXT_DARK }) do |t|
      t.columns(1..4).align = :right
    end
    pdf.move_down 12
  end

  def render_statute_summary(pdf)
    pdf.start_new_page if pdf.cursor < 140
    section_title(pdf, "Statutory Deadlines, Refundable Cap & Interest-Free Summary")

    basis_label = {
      "section_7502_postmark" => "IRC §7502 postmark",
      "actual_filing_date" => "actual filing date",
      "expected_filing_date" => "expected filing date",
      "current_chst_date" => "current ChST date"
    }.fetch(statute.filing_date_basis.to_s, statute.filing_date_basis.to_s.humanize.downcase)
    rows = [
      [ "Effective Filing Date", "#{statute.effective_filing_date&.iso8601 || '—'} (#{basis_label})",
        "§6513(c) Deemed Date", statute.deemed_filing_date&.iso8601 || "—" ],
      [ "3-Year Deadline", statute.three_year_expires_on&.iso8601 || "—",
        "Controlling Assessment Statute", statute.assessment_statute_expires_on&.iso8601 || "—" ]
    ]

    if statute.paid_recovery || statute.unpaid_abatement_exempt
      refund_text = statute.unpaid_abatement_exempt ? "Exempt (unpaid abatement)" : (statute.refund_statute_expires_on&.iso8601 || "—")
      cap_text = if statute.unpaid_abatement_exempt
        "Not applicable"
      elsif statute.recoverable_cap
        "#{money(statute.recoverable_cap)} (requested #{money(statute.requested_refund)})"
      else
        "Unverified"
      end
      rows << [ "Controlling Refund Statute", refund_text, "Recoverable Cap", cap_text ]
    end

    if correction.process_type == "underreported"
      if_text = statute.interest_free_eligible ? "Eligible (26 CFR §31.6205-1)" : "Not interest-free"
      rows << [ "Discovery Due Date", statute.discovery_due_date&.iso8601 || "Not set", "Interest-Free Status", if_text ]
      if statute.paired_claim_credit_prohibited
        rows << [ "Paired Claim Credit Rule", { content: statute.paired_claim_credit_notice, colspan: 3 } ]
      end
    end

    pdf.table(rows, width: pdf.bounds.width, column_widths: [ 115, 155, 125, pdf.bounds.width - 395 ],
      cell_style: { size: 8, padding: [ 3.5, 5 ], border_color: BORDER_COLOR, text_color: TEXT_DARK }) do |t|
      t.columns(0).font_style = :bold
      t.columns(0).background_color = ROW_ALT
      t.columns(2).font_style = :bold
      t.columns(2).background_color = ROW_ALT
    end
    pdf.move_down 12
  end

  def render_part2_and_cawr(pdf)
    pdf.start_new_page if pdf.cursor < 150
    section_title(pdf, "Part 2 — Certifications & Line 3 CAWR / W-2c Linkage")

    part2 = correction.part2_certifications.to_h
    cawr = correction.cawr_w2_certification.to_h
    checked_part2 = PART2_LABELS.select { |key, _| part2[key] == true }.values

    part2_text = if correction.process_type == "underreported"
      "Not applicable (underreported tax uses Part 2 Line 3 CAWR certification only)."
    elsif checked_part2.any?
      checked_part2.join("\n")
    else
      "Not yet certified."
    end

    cawr_lines = []
    cawr_lines << "Line 3 CAWR statement: #{cawr['line_3_certified'] == true ? 'Certified' : 'Not certified'}"
    cawr_lines << "W-2 / W-2c status: #{CAWR_STATUS_LABELS.fetch(cawr['w2_status'], cawr['w2_status'].presence || 'Not selected')}"
    if cawr.key?("w2c_required")
      cawr_lines << "Forms W-2c required: #{cawr['w2c_required'] ? 'Yes' : 'No'}"
    end

    comparison = certifications.cawr_comparison
    if comparison
      batch_info = comparison[:linked_batch]
      cawr_lines << "Linked W-2c batch: #{batch_info[:display_name]} (#{batch_info[:status].humanize}, #{batch_info[:employee_count]} employees)"
      if comparison[:aligned]
        cawr_lines << "FICA alignment: Reconciled with linked W-2c batch"
      else
        cawr_lines << "FICA alignment: #{comparison[:discrepancies].size} discrepancy(ies) noted"
        comparison[:discrepancies].each do |entry|
          cawr_lines << "  • #{entry[:label]}: 941-X #{signed_money(entry[:form_941x_delta])} vs W-2c #{signed_money(entry[:w2c_delta])}"
        end
      end
    elsif correction.linked_w2c_batch_id.present?
      cawr_lines << "Linked W-2c batch ID: ##{correction.linked_w2c_batch_id}"
    end
    cawr_lines << "CAWR explanation: #{redact(cawr['explanation'])}" if cawr["explanation"].present?
    cawr_lines << "Discrepancy explanation: #{redact(cawr['discrepancy_explanation'])}" if cawr["discrepancy_explanation"].present?

    rows = [
      [ { content: "Process Certifications (Lines 4–5)", font_style: :bold, background_color: ROW_ALT }, part2_text ],
      [ { content: "Line 3 CAWR & W-2c Linkage", font_style: :bold, background_color: ROW_ALT }, cawr_lines.join("\n") ]
    ]

    pdf.table(rows, width: pdf.bounds.width, column_widths: [ 155, pdf.bounds.width - 155 ],
      cell_style: { size: 8, padding: [ 4, 6 ], border_color: BORDER_COLOR, text_color: TEXT_DARK })
    pdf.move_down 12
  end

  def render_part4_explanation(pdf)
    pdf.start_new_page if pdf.cursor < 90
    section_title(pdf, "Part 4 — Explanation of Corrections")
    explanation = redact(correction.part4_explanation.to_s.strip.presence || "Not entered.")
    pdf.indent(6, 6) do
      pdf.font_size(8.5) { pdf.text explanation, color: TEXT_DARK, leading: 2 }
    end

    part2 = correction.part2_certifications.to_h
    if correction.process_type == "overreported_claim" &&
        part2["near_expiration_protective_claim"] == true &&
        part2["line_43_protective_claim_explanation"].present?
      pdf.move_down 8
      pdf.start_new_page if pdf.cursor < 70
      pdf.font_size(9) { pdf.text "Part 4 / Line 43 — Near-Expiration Protective Claim Explanation", style: :bold, color: HEADER_COLOR }
      pdf.move_down 3
      pdf.indent(6, 6) do
        pdf.font_size(8.5) { pdf.text redact(part2["line_43_protective_claim_explanation"]), color: TEXT_DARK, leading: 2 }
      end
    end
    pdf.move_down 12
  end

  def render_schedule_b(pdf)
    pdf.start_new_page if pdf.cursor < 180
    section_title(pdf, "Schedule B (Form 941) — Depositor Schedule & Amended Liability Summary")

    summary_rows = [
      [ "Depositor Schedule", schedule_b.depositor_schedule&.humanize || "Not selected",
        "Schedule B Mode", schedule_b.mode_label || "Undetermined" ],
      [ "Assessed FTD Penalty", yes_no(schedule_b.has_assessed_ftd_penalty),
        "FTD Penalty Caused by Schedule B Error", yes_no(schedule_b.ftd_penalty_caused_by_schedule_b_error) ],
      [ "Prior FTD Abatement / Interest-Free", yes_no(schedule_b.prior_ftd_abatement_or_interest_free),
        "Disposition", schedule_b.disposition_explanation ]
    ]
    pdf.table(summary_rows, width: pdf.bounds.width, column_widths: [ 120, 115, 130, pdf.bounds.width - 365 ],
      cell_style: { size: 8, padding: [ 3.5, 5 ], border_color: BORDER_COLOR, text_color: TEXT_DARK }) do |t|
      t.columns(0).font_style = :bold
      t.columns(0).background_color = ROW_ALT
      t.columns(2).font_style = :bold
      t.columns(2).background_color = ROW_ALT
    end
    pdf.move_down 8

    return unless schedule_b.mode == "reconciled_amended_schedule_b"

    render_reconciled_schedule_b_table(pdf)
  end

  def render_reconciled_schedule_b_table(pdf)
    pdf.font_size(9) { pdf.text "Reconciled Amended Schedule B — Daily Tax Liabilities", style: :bold, color: HEADER_COLOR }
    pdf.move_down 4

    months = schedule_b.month_metadata
    daily = schedule_b.daily_liabilities
    max_days = months.map { |m| m[:days_in_month] }.max || 31
    active_days = (1..max_days).select do |day|
      months.any? { |m| daily.dig(m[:key], day.to_s).present? }
    end

    header = [ "Day" ] + months.map { |m| "Month #{m[:slot]} (#{m[:name]})" }
    rows = [ header.map { |text| { content: text, font_style: :bold, background_color: HEADER_BG } } ]

    if active_days.empty?
      rows << [ { content: "No daily liabilities entered.", colspan: 4, align: :center, text_color: TEXT_MUTED } ]
    else
      active_days.each do |day|
        rows << [ day.to_s ] + months.map do |m|
          if day > m[:days_in_month]
            "—"
          elsif daily.dig(m[:key], day.to_s).present?
            money(daily.dig(m[:key], day.to_s))
          else
            "$0.00"
          end
        end
      end
    end

    rows << [
      { content: "Month Subtotal", font_style: :bold, background_color: ROW_ALT },
      *months.map { |m| { content: money(schedule_b.month_totals[m[:key]]), font_style: :bold, background_color: ROW_ALT } }
    ]

    pdf.table(rows, width: pdf.bounds.width, header: true,
      column_widths: { 0 => 70, 1 => 154, 2 => 154, 3 => pdf.bounds.width - 378 },
      cell_style: { size: 8, padding: [ 3, 6 ], border_color: BORDER_COLOR, text_color: TEXT_DARK }) do |t|
      t.columns(1..3).align = :right
    end
    pdf.move_down 6

    target_text = schedule_b.resolved_target_total_liability ? money(schedule_b.resolved_target_total_liability) : "Not entered"
    diff_text = schedule_b.reconciliation_difference ? signed_money(schedule_b.reconciliation_difference) : "—"
    status_text = schedule_b.reconciled ? "Reconciled ($0.00 variance)" : "Out of balance (#{diff_text})"

    reconcile_rows = [
      [ "Amended Schedule B Quarter Total", money(schedule_b.quarter_total),
        "Corrected Form 941 Line 12 Target", target_text ],
      [ "Reconciliation Variance", diff_text, "Reconciliation Status", status_text ]
    ]
    pdf.table(reconcile_rows, width: pdf.bounds.width, column_widths: [ 145, 115, 145, pdf.bounds.width - 405 ],
      cell_style: { size: 8, padding: [ 3.5, 5 ], border_color: BORDER_COLOR, text_color: TEXT_DARK }) do |t|
      t.columns(0).font_style = :bold
      t.columns(0).background_color = ROW_ALT
      t.columns(2).font_style = :bold
      t.columns(2).background_color = ROW_ALT
    end
  end

  def original_return_label(source = correction)
    if source.original_filing_record
      rec = source.original_filing_record
      "In-app Form 941, confirmation #{redact(rec.confirmation_number)} (#{rec.status.humanize.downcase})"
    elsif source.external_original_reference.present?
      ref = source.external_original_reference.to_h
      parts = [
        redact(ref["provider_label"]),
        ref["confirmation_number"].present? ? "confirmation #{redact(ref['confirmation_number'])}" : nil,
        ref["original_filed_on"].present? ? "filed #{ref['original_filed_on']}" : nil
      ].compact
      parts.join(", ").presence || "External prior provider"
    elsif source == correction && (inherited = Form941x::BaselineResolver.new(correction).inherited_source)
      "Inherited from #{inherited.label} (#{original_return_label(inherited)})"
    else
      "Not linked"
    end
  end

  def section_title(pdf, title)
    pdf.font_size(10.5) { pdf.text title, style: :bold, color: HEADER_COLOR }
    pdf.move_down 4
  end

  def format_ein(ein)
    ein.to_s.strip.presence || "Not on file"
  end

  def redact(text)
    W2c::Fields.redact_ssn_text(text.to_s)
  end

  def money(value)
    amount = BigDecimal(value.to_s.presence || "0").round(2, BigDecimal::ROUND_HALF_UP)
    whole, cents = format("%.2f", amount.abs).split(".")
    "#{'-' if amount.negative?}$#{whole.reverse.scan(/\d{1,3}/).join(',').reverse}.#{cents}"
  rescue ArgumentError
    "$0.00"
  end

  def signed_money(value)
    amount = BigDecimal(value.to_s.presence || "0").round(2, BigDecimal::ROUND_HALF_UP)
    return "$0.00" if amount.zero?

    amount.positive? ? "+#{money(amount)}" : money(amount)
  rescue ArgumentError
    "$0.00"
  end

  def yes_no(value)
    value ? "Yes" : "No"
  end
end
