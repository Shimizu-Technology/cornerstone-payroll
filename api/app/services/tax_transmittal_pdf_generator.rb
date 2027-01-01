# frozen_string_literal: true

# A Tax Practice transmittal's PDF (#978), on the same shared
# TransmittalPdfLayout as Payroll general transmittals. It needs no company:
# the firm details come from the organization's TaxPracticeSetting, and a
# demo organization's PDF carries a DEMO watermark and the demo footer line
# on every page.
class TaxTransmittalPdfGenerator
  TEMPLATE_VERSION = "tax-transmittal-v1"
  DEMO_TEXT = "Demo organization. Not a real tax record."
  WATERMARK = "DEMO"

  attr_reader :transmittal, :organization, :settings

  def initialize(transmittal, organization:, settings: TaxPracticeSetting.current_for(organization))
    @transmittal = transmittal
    @organization = organization
    @settings = settings
  end

  def generate
    TransmittalPdfLayout.new(
      title: transmittal.transmittal_number,
      prepared_line: "Prepared by #{firm_name} for #{client_name}",
      summary_rows: summary_rows,
      groups: groups,
      total_line: ("Total listed amount  #{TransmittalPdfLayout.money(total_cents / 100.0)}" if total_cents.positive?),
      notes: [ transmittal.notes ].compact,
      numbered_notes: false,
      sections: [ TransmittalPdfLayout::Section.new(title: "INSTRUCTIONS", text: settings.transmittal_instructions) ],
      footer_text: "#{settings.pdf_footer_text.presence || firm_name} · #{TEMPLATE_VERSION}",
      demo: demo?,
      demo_text: DEMO_TEXT,
      watermark: WATERMARK
    ).render
  end

  # Only letters, digits, '.', '_' and '-' reach the header (the stored number
  # allows nothing else either), so no path, quote or line break gets in.
  def filename
    "transmittal-#{transmittal.transmittal_number.to_s.gsub(/[^A-Za-z0-9._-]/, '_').delete_prefix('.')}.pdf"
  end

  def demo?
    organization.demo? == true
  end

  private

  def firm_name
    settings.firm_display_name.presence || organization.name
  end

  def client_name
    transmittal.tax_client.display_name.presence || "the client"
  end

  def summary_rows
    rows = [
      [ "NUMBER", transmittal.transmittal_number ],
      [ "DATE", TransmittalPdfLayout.date(transmittal.transmittal_date) ],
      [ "CLIENT", client_name ],
      [ "FROM", firm_block ]
    ]
    rows << [ "TAX RETURN", return_label ] if transmittal.tax_return
    recipient = [ transmittal.recipient_name, transmittal.recipient_email ].compact_blank.join("\n")
    rows << [ "RECIPIENT", recipient ] if recipient.present?
    rows
  end

  def firm_block
    contact = [ settings.firm_phone, settings.firm_email ].compact_blank.join(" · ")
    [ firm_name, settings.firm_address, contact ].compact_blank.join("\n")
  end

  def return_label
    tax_return = transmittal.tax_return
    [ tax_return.tax_year, tax_return.display_form_type, tax_return.return_type.humanize, tax_return.display_agency ].compact_blank.join(" · ")
  end

  def groups
    Array(transmittal.items).group_by { |item| item["kind"] }.sort_by { |kind, _| TaxTransmittal::ITEM_KINDS.index(kind) || 99 }
      .map do |kind, items|
        TransmittalPdfLayout::Group.new(label: TaxTransmittal::ITEM_GROUPS.fetch(kind, "Additional items"),
          items: items.map { |item| layout_item(item) })
      end
  end

  def layout_item(item)
    lines = []
    lines << line("Quantity: #{item['quantity']}") if item["quantity"].to_i > 1
    lines << line("Amount: #{TransmittalPdfLayout.money(item['amount_cents'] / 100.0)}") if item["amount_cents"].is_a?(Integer)
    lines << line(item["description"]) if item["description"].present?
    TransmittalPdfLayout::Item.new(heading: item["title"], lines: lines)
  end

  def line(text)
    TransmittalPdfLayout::Line.new(text: text)
  end

  def total_cents
    transmittal.items_total_cents
  end
end
