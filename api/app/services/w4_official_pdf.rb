# frozen_string_literal: true

# A fixed, print-ready overlay on the exact registered IRS form. The filled
# certificate is evidence, so widgets and scripts are omitted from the copy.
class W4OfficialPdf < OfficialPdfOverlay
  VERSION = "w4-overlay-v1"
  PAGE_SIZE = [ 611.976, 791.968 ].freeze

  def initialize(form_year:, entries:, signed_on:, typed_name: nil, agency: nil)
    @edition = W4FormEdition.fetch(form_year)
    @entries = entries.stringify_keys
    @signed_on = signed_on
    @typed_name = typed_name
    @agency = agency
    super(template_path: edition.template_path, page_sizes: [ PAGE_SIZE ])
  end

  def generate
    unless Digest::SHA256.file(template_path).hexdigest == edition.template_sha256
      raise TemplateUnavailableError, "The registered Form W-4 template could not be verified."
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
    raise TemplateUnavailableError, "The registered Form W-4 template is unavailable."
  end

  private

  attr_reader :edition, :entries, :signed_on, :typed_name, :agency

  def prepare_template_page(page)
    page.delete(:Annots)
    page.delete(:AA)
  end

  def draw_page(pdf, page_number)
    return unless page_number == 1

    fields = edition.field_map
    first_names = [ entries["first_name"], entries["middle_initial"] ].compact_blank.join(" ")
    address = [ entries["address_line1"], entries["address_line2"] ].compact_blank.join(", ")
    locality = [ entries["city"], [ entries["state"], entries["zip"] ].compact_blank.join(" ") ].compact_blank.join(", ")
    draw_text_box(pdf, fields.fetch(:first_names), first_names)
    draw_text_box(pdf, fields.fetch(:last_name), entries["last_name"])
    draw_text_box(pdf, fields.fetch(:address), address)
    draw_text_box(pdf, fields.fetch(:locality), locality)
    draw_text_box(pdf, fields.fetch(:ssn), formatted_ssn)
    draw_steps(pdf, fields)
    if entries["nonresident_alien"] == true && entries["nra_notation"] == true
      draw_text_box(pdf, fields.fetch(:nra_notation), "Nonresident Alien", align: :right)
    end
    draw_text_box(pdf, fields.fetch(:signature), typed_name)
    draw_text_box(pdf, fields.fetch(:signed_on), date_string(signed_on))
    draw_copy_label(pdf)
    draw_employer(pdf, fields) if agency
  end

  def draw_steps(pdf, fields)
    if entries["withholding_exempt"] == true
      draw_checkbox(pdf, fields.fetch(:exempt), true)
      return
    end
    filing_status = entries["filing_status"].to_s
    filing_status = "single" if filing_status == "married_separate"
    if filing_status.in?(%w[single married head_of_household])
      draw_checkbox(pdf, fields.fetch(filing_status.to_sym), true)
    end
    draw_checkbox(pdf, fields.fetch(:multiple_jobs), entries["w4_step2_multiple_jobs"] == true)
    %i[step3_children_credit step3_other_dependents_credit w4_dependent_credit w4_step4a_other_income
      w4_step4b_deductions additional_withholding].each do |field|
      value = entries[field.to_s]
      draw_text_box(pdf, fields.fetch(field), money_string(value), align: :right) if value.present?
    end
  end

  def draw_copy_label(pdf)
    label = if agency && agency[:ssn].blank?
      "Agency copy - original SSN could not be verified. Only the last four digits are shown."
    elsif agency
      "Agency copy"
    elsif typed_name.present?
      "Electronically signed - SSN masked"
    else
      "Paper transcription - see the signed original"
    end
    draw_text_box(pdf, [ 36, 760, 576, 773 ], label, align: :right)
    draw_text_box(pdf, [ 36, 18, 576, 31 ], "Nonresident alien", align: :right) if entries["nonresident_alien"] == true && !entries.key?("nra_notation")
  end

  def agency_signing_record
    signature = agency.fetch(:signature)
    employer = agency.fetch(:employee).company
    pdf = PdfUnicodeFont.document(cjk: false, page_size: PAGE_SIZE, margin: 48)
    pdf.text "Form W-4 signing record", size: 18, style: :bold
    pdf.move_down 18
    pdf.text "#{employer.name} certifies that #{signature.typed_name} furnished this Form W-4 electronically.", size: 11
    pdf.move_down 18
    fields = {
      "Signing mode" => signature.assisted_in_person? ? "In-person assisted" : "Self-service",
      "Signed at (UTC)" => signature.signed_at.utc.iso8601,
      "Received on (Guam)" => signature.received_on.iso8601
    }
    if signature.assisted_in_person?
      fields["Facilitator role"] = signature.assisted_by_role.to_s.humanize
      fields["Photo ID checked"] = EmployeeW4AssistedSession.id_type_label(signature.assisted_id_type)
      fields["ID check attested at (UTC)"] = signature.assisted_id_attested_at.utc.iso8601
      fields["Device handoff locked at (UTC)"] = signature.assisted_handoff_at.utc.iso8601
    else
      fields["Second factor verified at (UTC)"] = signature.second_factor_verified_at.utc.iso8601
    end
    fields.merge!(
      "Authentication level" => signature.auth_level,
      "Ceremony digest" => signature.ceremony_digest,
      "Payload SHA-256" => signature.payload_sha256
    )
    fields.each do |label, value|
      pdf.text label, size: 11, style: :bold
      pdf.text value, size: 11
      pdf.move_down 10
    end
    pdf.render
  end

  def draw_employer(pdf, fields)
    employer = agency.fetch(:employee).company
    draw_text_box(pdf, fields.fetch(:employer), [ employer.name, employer.full_address ].compact_blank.join("\n"), size: 8)
    draw_text_box(pdf, fields.fetch(:hire_date), date_string(agency.fetch(:employee).hire_date))
    draw_text_box(pdf, fields.fetch(:ein), employer.ein)
  end

  def formatted_ssn
    full = W4SsnFingerprint.digits(agency&.fetch(:ssn))
    return "#{full[0, 3]}-#{full[3, 2]}-#{full[5, 4]}" if full

    last4 = entries["ssn_last4"].to_s
    "***-**-#{last4}" if last4.match?(/\A[0-9]{4}\z/)
  end
end
