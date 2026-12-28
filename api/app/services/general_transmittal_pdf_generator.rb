# frozen_string_literal: true

# A Payroll general transmittal's PDF. The page layout is the shared,
# company-agnostic TransmittalPdfLayout (#978); this class only decides what a
# company's transmittal prints.
class GeneralTransmittalPdfGenerator
  TEMPLATE_VERSION = "unified-transmittal-v1"

  attr_reader :transmittal, :company

  def initialize(transmittal)
    @transmittal = transmittal
    @company = transmittal.company
  end

  def generate
    TransmittalPdfLayout.new(
      title: transmittal.title,
      prepared_line: "Prepared by #{preparer_name} for #{company.name}",
      summary_rows: summary_rows,
      groups: groups,
      total_line: ("Total listed amount  #{fmt(total_amount)}" if total_amount.positive?),
      notes: transmittal.notes,
      footer_text: "Cornerstone Payroll · #{TEMPLATE_VERSION}",
      demo: DemoPdfFooter.demo?(company: company)
    ).render
  end

  def filename
    date = transmittal.transmittal_date&.iso8601 || Date.current.iso8601
    safe_title = transmittal.title.to_s.parameterize.presence || "general-transmittal"
    "#{safe_title}_#{date}.pdf"
  end

  private

  def summary_rows
    rows = [
      [ "TRANSMITTAL DATE", format_date(transmittal.transmittal_date) ],
      [ "CLIENT", company.name ]
    ]
    rows << [ "PAY PERIOD", pay_period_label ] if transmittal.pay_period.present?
    rows << [ "PAY DATE", format_date(transmittal.pay_period.pay_date) ] if transmittal.pay_period&.pay_date
    rows << [ "RECIPIENT", transmittal.recipient_name ] if transmittal.recipient_name.present?
    rows
  end

  def groups
    grouped_items.map do |label, items|
      TransmittalPdfLayout::Group.new(label: label, items: items.map { |item| layout_item(item) },
        highlight: label == "Calculated payroll obligations")
    end
  end

  def layout_item(item)
    lines = []
    lines << line("Check #: #{item.check_number}") if item.check_number.present?
    lines << line("Payable to: #{item.payable_to}") if item.payable_to.present?
    lines << line("Amount: #{fmt(item.amount)}") if item.amount.present?
    if item.calculated_obligation?
      lines << line("Calculated obligation — not payment evidence", color: TransmittalPdfLayout::CAUTION, style: :italic)
    end
    Array(item.details).each do |detail|
      next if detail.blank?

      lines << line(detail.to_s)
    end
    TransmittalPdfLayout::Item.new(heading: item.title, lines: lines)
  end

  def line(text, **options)
    TransmittalPdfLayout::Line.new(text: text, **options)
  end

  def preparer_name
    transmittal.preparer_name.presence || "Cornerstone Tax Services"
  end

  def total_amount
    transmittal.included_items.sum { |item| (item.amount || 0).to_d }
  end

  def grouped_items
    transmittal.included_items.group_by do |item|
      case item.item_type
      when "check" then "Checks"
      when "report", "document" then "Reports and documents"
      when "tax_obligation" then "Calculated payroll obligations"
      else "Additional items"
      end
    end
  end

  def pay_period_label
    DateRangeLabel.join(format_date(transmittal.pay_period.start_date), format_date(transmittal.pay_period.end_date), " – ")
  end

  def fmt(value)
    TransmittalPdfLayout.money(value)
  end

  def format_date(date)
    TransmittalPdfLayout.date(date)
  end
end
