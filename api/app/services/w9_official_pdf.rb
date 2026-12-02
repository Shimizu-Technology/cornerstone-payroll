# frozen_string_literal: true

# Fixed, print-ready overlay on official IRS Form W-9 (Rev. March 2024).
# Stored copies mask the TIN to its last four digits (or print "Applied For");
# admin-only agency/payer copies draw the verified full original TIN plus
# visible Part II item 2 strikeout lines and a second-page signing record.
class W9OfficialPdf < OfficialPdfOverlay
  VERSION = "w9-overlay-v1"
  PAGE_SIZE = [ 611.976, 791.968 ].freeze

  def initialize(form_revision: W9Digital::FORM_REVISION, payload:, signed_on:, typed_name:, signer_title: nil, requester: nil, agency: nil)
    @edition = W9FormEdition.fetch(form_revision)
    @payload = payload.stringify_keys
    @signed_on = signed_on
    @typed_name = typed_name
    @signer_title = signer_title
    @requester = requester
    @agency = agency
    super(template_path: edition.template_path, page_sizes: [ PAGE_SIZE ])
  end

  def generate
    unless Digest::SHA256.file(template_path).hexdigest == edition.template_sha256
      raise TemplateUnavailableError, "The registered Form W-9 template could not be verified."
    end

    form = super(page_count: edition.page_count)
    return form unless agency

    pages = CombinePDF.parse(form).pages
    output = CombinePDF.new
    output << pages.first
    output << CombinePDF.parse(agency_signing_record).pages.first
    pages.drop(1).each { |page| output << page }
    output.to_pdf
  rescue Errno::ENOENT
    raise TemplateUnavailableError, "The registered Form W-9 template is unavailable."
  end

  private

  attr_reader :edition, :payload, :signed_on, :typed_name, :signer_title, :requester, :agency

  def prepare_template_page(page)
    page.delete(:Annots)
    page.delete(:AA)
  end

  def draw_page(pdf, page_number)
    return unless page_number == 1

    fields = edition.field_map
    draw_text_box(pdf, fields.fetch(:line1_name), payload["line1_name"])
    draw_text_box(pdf, fields.fetch(:line2_business_name), payload["line2_business_name"])
    draw_tax_classification(pdf, fields)
    draw_text_box(pdf, fields.fetch(:line4_exempt_payee_code), payload["line4_exempt_payee_code"], align: :center)
    draw_text_box(pdf, fields.fetch(:line4_fatca_exemption_code), payload["line4_fatca_exemption_code"], align: :center)
    draw_text_box(pdf, fields.fetch(:line5_address), payload["line5_address"])
    locality = [ payload["line6_city"], [ payload["line6_state"], payload["line6_zip"] ].compact_blank.join(" ") ].compact_blank.join(", ")
    draw_text_box(pdf, fields.fetch(:line6_city_state_zip), locality)
    draw_text_box(pdf, fields.fetch(:requester), requester, size: 8) if requester.present?
    draw_text_box(pdf, fields.fetch(:line7_account_numbers), payload["line7_account_numbers"])
    draw_tin(pdf, fields)
    draw_item2_strikeout(pdf) if payload["backup_withholding_item2_struck"] == true
    signature_line = [ typed_name, (signer_title.present? ? "(#{signer_title})" : nil) ].compact.join(" ")
    draw_text_box(pdf, fields.fetch(:signature), signature_line)
    draw_text_box(pdf, fields.fetch(:signed_on), date_string(signed_on))
    draw_copy_label(pdf)
  end

  def draw_tax_classification(pdf, fields)
    classification = payload["line3a_tax_classification"].to_s
    if W9Digital::TAX_CLASSIFICATIONS.include?(classification)
      draw_checkbox(pdf, fields.fetch(classification.to_sym), true)
    end
    if classification == "llc" && payload["line3a_llc_tax_code"].present?
      draw_text_box(pdf, fields.fetch(:line3a_llc_tax_code), payload["line3a_llc_tax_code"].to_s.upcase, align: :center)
    end
    if classification == "other" && payload["line3a_other_description"].present?
      draw_text_box(pdf, fields.fetch(:line3a_other_description), payload["line3a_other_description"], size: 8)
    end
    draw_checkbox(pdf, fields.fetch(:line3b_foreign_partners), payload["line3b_foreign_partners"] == true)
  end

  def draw_tin(pdf, fields)
    tin_type = payload["tin_type"].to_s
    if tin_type == "applied_for"
      target = payload["line3a_tax_classification"] == "individual_sole_proprietor" ? :ssn_applied_for : :ein_applied_for
      draw_text_box(pdf, fields.fetch(target), "Applied For", size: 10, align: :center)
      return
    end

    full = W9TinFingerprint.digits(agency&.fetch(:tin, nil))
    last4 = payload["tin_last4"].to_s

    if tin_type == "ein"
      if full
        draw_text_box(pdf, fields.fetch(:ein_1), full[0, 2], size: 11, align: :center)
        draw_text_box(pdf, fields.fetch(:ein_2), full[2, 7], size: 11, align: :center)
      elsif last4.match?(/\A[0-9]{4}\z/)
        draw_text_box(pdf, fields.fetch(:ein_1), "**", size: 11, align: :center)
        draw_text_box(pdf, fields.fetch(:ein_2), "***#{last4}", size: 11, align: :center)
      end
    elsif tin_type.in?(%w[ssn itin])
      if full
        draw_text_box(pdf, fields.fetch(:ssn_1), full[0, 3], size: 11, align: :center)
        draw_text_box(pdf, fields.fetch(:ssn_2), full[3, 2], size: 11, align: :center)
        draw_text_box(pdf, fields.fetch(:ssn_3), full[5, 4], size: 11, align: :center)
      elsif last4.match?(/\A[0-9]{4}\z/)
        draw_text_box(pdf, fields.fetch(:ssn_1), "***", size: 11, align: :center)
        draw_text_box(pdf, fields.fetch(:ssn_2), "**", size: 11, align: :center)
        draw_text_box(pdf, fields.fetch(:ssn_3), last4, size: 11, align: :center)
      end
    end
  end

  def draw_item2_strikeout(pdf)
    pdf.save_graphics_state do
      pdf.stroke_color "000000"
      pdf.line_width = 1.2
      edition.item2_strikeout_lines.each do |x1, y1, x2, y2|
        pdf.stroke_line [ x1, y1 ], [ x2, y2 ]
      end
    end
    draw_text_box(pdf, [ 215.0, 281.0, 574.0, 293.0 ], "[ITEM 2 CROSSED OUT BY SIGNER - SUBJECT TO BACKUP WITHHOLDING]", size: 7, align: :right)
  end

  def draw_copy_label(pdf)
    label = if agency && payload["tin_type"] != "applied_for" && agency[:tin].blank?
      "Agency / payer copy - original TIN could not be verified. Masked TIN shown."
    elsif agency
      "Agency / payer copy"
    else
      "Electronically signed - TIN masked"
    end
    draw_text_box(pdf, [ 36, 760, 576, 773 ], label, align: :right)
  end

  def agency_signing_record
    submission = agency.fetch(:submission)
    payer = submission.company
    pdf = PdfUnicodeFont.document(cjk: false, page_size: PAGE_SIZE, margin: 48)
    pdf.text "Form W-9 electronic signing record", size: 18, style: :bold
    pdf.move_down 16
    pdf.text "#{payer.name} certifies that #{submission.typed_name} furnished this Form W-9 (Rev. March 2024) electronically.", size: 11
    pdf.move_down 16
    rows = {
      "Form revision" => submission.form_revision,
      "TIN type" => submission.tin_type.to_s.upcase,
      "Part II item 2 struck out (backup withholding)" => submission.backup_withholding_item2_struck? ? "Yes" : "No",
      "Signed at (UTC)" => submission.signed_at&.utc&.iso8601,
      "Received on (Guam)" => submission.received_on&.iso8601,
      "Authentication method" => submission.auth_method,
      "Verified at (UTC)" => submission.verified_at&.utc&.iso8601,
      "Ceremony digest" => submission.ceremony_digest,
      "Payload SHA-256" => submission.payload_sha256,
      "Access events recorded" => Array(submission.access_events).size.to_s
    }.compact
    rows.each do |label, value|
      pdf.text label, size: 10, style: :bold
      pdf.text value.to_s, size: 10
      pdf.move_down 8
    end
    pdf.render
  end
end
