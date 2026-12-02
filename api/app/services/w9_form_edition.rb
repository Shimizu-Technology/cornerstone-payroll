# frozen_string_literal: true

# Registered IRS Form W-9 revisions. Adding a revision is a reviewed change
# pinned to the exact IRS PDF asset and its SHA-256 digest.
class W9FormEdition
  FIELDS_2024_03 = {
    line1_name: [ 58.6, 659.967, 576.0, 673.967 ],
    line2_business_name: [ 58.6, 635.966, 576.0, 649.967 ],
    individual_sole_proprietor: [ 73.0, 603.719, 81.0, 611.719 ],
    c_corporation: [ 180.0, 603.719, 188.0, 611.719 ],
    s_corporation: [ 252.0, 603.719, 260.0, 611.719 ],
    partnership: [ 324.0, 603.719, 332.0, 611.719 ],
    trust_estate: [ 388.8, 603.719, 396.8, 611.719 ],
    llc: [ 72.999, 590.47, 80.999, 598.47 ],
    line3a_llc_tax_code: [ 417.6, 588.97, 446.4, 599.969 ],
    other: [ 72.999, 553.97, 80.999, 561.97 ],
    line3a_other_description: [ 162.4, 551.97, 446.4, 563.969 ],
    line3b_foreign_partners: [ 440.6, 520.971, 448.6, 528.971 ],
    line4_exempt_payee_code: [ 543.6, 587.97, 576.0, 599.969 ],
    line4_fatca_exemption_code: [ 500.6, 551.97, 576.0, 563.969 ],
    line5_address: [ 58.6, 491.966, 388.05, 505.967 ],
    line6_city_state_zip: [ 58.6, 467.968, 388.05, 481.969 ],
    requester: [ 389.8, 467.968, 576.0, 505.967 ],
    line7_account_numbers: [ 58.6, 443.967, 576.0, 457.968 ],
    ssn_1: [ 417.6, 395.968, 460.8, 419.969 ],
    ssn_2: [ 475.2, 395.968, 504.0, 419.969 ],
    ssn_3: [ 518.4, 395.968, 576.0, 419.969 ],
    ssn_applied_for: [ 417.6, 395.968, 576.0, 419.969 ],
    ein_1: [ 417.6, 347.966, 446.4, 371.967 ],
    ein_2: [ 460.8, 347.966, 561.6, 371.967 ],
    ein_applied_for: [ 417.6, 347.966, 561.6, 371.967 ],
    signature: [ 132.0, 193.0, 380.0, 210.0 ],
    signed_on: [ 415.0, 193.0, 574.0, 210.0 ]
  }.transform_values(&:freeze).freeze

  # Exact horizontal strikeout lines over the 3 printed lines of Part II item 2
  # on official IRS Form W-9 (Rev. March 2024), page 1.
  ITEM2_STRIKEOUT_LINES_2024_03 = [
    [ 36.0, 306.5, 561.0, 306.5 ],
    [ 45.0, 296.9, 572.5, 296.9 ],
    [ 45.0, 287.3, 207.0, 287.3 ]
  ].map(&:freeze).freeze

  CERTIFICATION_TEXT_2024_03 = <<~TEXT.strip.freeze
    Under penalties of perjury, I certify that:
    1. The number shown on this form is my correct taxpayer identification number (or I am waiting for a number to be issued to me); and
    2. I am not subject to backup withholding because (a) I am exempt from backup withholding, or (b) I have not been notified by the Internal Revenue Service (IRS) that I am subject to backup withholding as a result of a failure to report all interest or dividends, or (c) the IRS has notified me that I am no longer subject to backup withholding; and
    3. I am a U.S. citizen or other U.S. person (defined below); and
    4. The FATCA code(s) entered on this form (if any) indicating that I am exempt from FATCA reporting is correct.
  TEXT

  DRAFT_PROGRAM_NOTICE_2024_03 = <<~TEXT.strip.freeze
    When you select Sign Form W-9, you are making the Part II certification above under penalties of perjury. Your electronic signature counts the same as signing the paper Form W-9 (Rev. March 2024). You are not required to sign electronically and may furnish a signed paper Form W-9 to the requester instead.
  TEXT

  Edition = Data.define(
    :revision,
    :label,
    :page_count,
    :source_url,
    :template_sha256,
    :field_map,
    :item2_strikeout_lines,
    :certification_text,
    :draft_program_notice
  ) do
    def template_path
      Rails.root.join("lib/assets/irs_form_w9_#{revision.tr('-', '_')}.pdf")
    end
  end

  EDITIONS = {
    "2024-03" => Edition.new(
      revision: "2024-03",
      label: "Form W-9 (Rev. March 2024)",
      page_count: 6,
      source_url: "https://www.irs.gov/pub/irs-pdf/fw9.pdf",
      template_sha256: "2d420cbb4123dcf1fb82595b2359cfbb5d81f00b9df9d359fcc7af361d093f53",
      field_map: FIELDS_2024_03,
      item2_strikeout_lines: ITEM2_STRIKEOUT_LINES_2024_03,
      certification_text: CERTIFICATION_TEXT_2024_03,
      draft_program_notice: DRAFT_PROGRAM_NOTICE_2024_03
    )
  }.freeze

  def self.current
    EDITIONS.fetch(W9Digital::FORM_REVISION)
  end

  def self.fetch(revision)
    EDITIONS[revision.to_s] || raise(KeyError, "No Form W-9 revision is recorded for #{revision}")
  end
end
