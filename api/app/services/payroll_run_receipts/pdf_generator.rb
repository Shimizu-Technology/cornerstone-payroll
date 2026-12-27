# frozen_string_literal: true

require "prawn"
require "prawn/table"

module PayrollRunReceipts
  # Printable PDF for an immutable Commit & Approval Receipt.
  # Staff PDFs include full lifecycle actors and a prominent VOIDED banner when
  # the pay period was later voided. Client PDFs omit internal-only staff names
  # (calculated_by, staff_approved_by, committed_by) and attribute commit to
  # Cornerstone Payroll. Demo companies receive a DEMO watermark and footer.
  class PdfGenerator
    HEADER_COLOR = "194BAA"
    TEXT_DARK = "111827"
    TEXT_MUTED = "4B5563"
    BORDER_COLOR = "D1D5DB"
    ROW_ALT = "F9FAFB"
    HEADER_BG = "EFF6FF"
    VOID_BG = "FEE2E2"
    VOID_BORDER = "DC2626"
    VOID_TEXT = "991B1B"

    def initialize(receipt:, audience: :staff)
      @receipt = receipt
      @audience = audience.to_sym
      @data = Presenter.call(receipt, audience: @audience)
    end

    def generate
      pdf = PdfUnicodeFont.document(
        page_size: "LETTER",
        margin: [ 36, 40, 42, 40 ]
      )

      render_header(pdf)
      render_void_banner(pdf) if data[:voided]
      render_metadata(pdf)
      render_totals(pdf)
      render_approval_and_lifecycle(pdf)

      PdfPreviewWatermark.apply(pdf, label: "DEMO") if demo?
      DemoPdfFooter.draw_prawn_footer(pdf, demo: demo?)
      pdf.render
    end

    def filename
      company_slug = data.dig(:company, "name").to_s.gsub(/[^a-zA-Z0-9]+/, "_").gsub(/\A_|_\z/, "").first(24).presence || "Payroll"
      "#{company_slug}_#{receipt.receipt_number}.pdf"
    end

    private

    attr_reader :receipt, :audience, :data

    def staff?
      audience == :staff
    end

    def demo?
      data.dig(:company, "demo") == true
    end

    def render_header(pdf)
      pdf.font_size(9) { pdf.text "CORNERSTONE PAYROLL", style: :bold, color: HEADER_COLOR }
      pdf.move_down 3
      pdf.font_size(16) { pdf.text data[:title], style: :bold, color: TEXT_DARK }
      pdf.move_down 2
      subtitle = "#{data.dig(:company, 'name')} · Receipt #{data[:receipt_number]}"
      subtitle = "[DEMO] #{subtitle}" if demo?
      pdf.font_size(10) { pdf.text subtitle, color: TEXT_MUTED }
      pdf.move_down 10
      pdf.stroke_color BORDER_COLOR
      pdf.stroke_horizontal_rule
      pdf.move_down 12
    end

    def render_void_banner(pdf)
      banner_text = data[:void_banner] || "VOIDED"
      pdf.bounding_box([ 0, pdf.cursor ], width: pdf.bounds.width) do
        pdf.fill_color VOID_BG
        pdf.stroke_color VOID_BORDER
        pdf.fill_and_stroke_rounded_rectangle([ 0, pdf.bounds.top ], pdf.bounds.width, 44, 4)
        pdf.fill_color VOID_TEXT
        pdf.indent(12, 12) do
          pdf.move_down 8
          pdf.font_size(11) { pdf.text banner_text, style: :bold }
          pdf.move_down 2
          pdf.font_size(8.5) do
            pdf.text "This payroll run was voided after commit. This receipt is preserved as an immutable historical record."
          end
        end
        pdf.move_down 8
      end
      pdf.fill_color TEXT_DARK
      pdf.move_down 12
    end

    def render_metadata(pdf)
      period = data[:pay_period]
      rows = [
        [ "Receipt Number", data[:receipt_number], "Run Type", data[:run_kind_label] ],
        [ "Pay Period", DateRangeLabel.join(format_date(period["start_date"]), format_date(period["end_date"]), " – "), "Pay Date", format_date(period["pay_date"]) ],
        [ "Issued (ChST)", data[:issued_at_chst] || "—", "Paychecks", data.dig(:totals, "paycheck_count").to_s ]
      ]
      if data[:review_revision].present?
        rows << [ "Review Revision", "Revision #{data[:review_revision]}", "Review Checksum", data[:review_checksum_short] || "—" ]
      end

      pdf.table(rows, width: pdf.bounds.width, column_widths: [ 95, 170, 95, pdf.bounds.width - 360 ], cell_style: {
        size: 8.5,
        padding: [ 4, 6, 4, 6 ],
        border_width: 0.5,
        border_color: BORDER_COLOR,
        text_color: TEXT_DARK
      }) do |table|
        table.columns(0).font_style = :bold
        table.columns(0).background_color = ROW_ALT
        table.columns(2).font_style = :bold
        table.columns(2).background_color = ROW_ALT
      end
      pdf.move_down 14
    end

    def render_totals(pdf)
      totals = data[:totals] || {}
      pdf.font_size(10.5) { pdf.text "Reconciled Payroll Totals", style: :bold, color: HEADER_COLOR }
      pdf.move_down 6

      rows = [
        [ { content: "Category", font_style: :bold }, { content: "Amount", font_style: :bold, align: :right } ],
        [ "Gross pay", format_money(totals["gross_pay"]) ],
        [ "Non-taxable pay", format_money(totals["non_taxable_pay"]) ],
        [ "Employee taxes withheld", format_money(totals["employee_taxes"]) ],
        [ "Other employee deductions", format_money(totals["other_employee_deductions"]) ],
        [ "Loan repayments", format_money(totals["loan_repayments"]) ],
        [ "Tips paid out", format_money(totals["tips_paid_out"]) ],
        [ { content: "Net pay", font_style: :bold }, { content: format_money(totals["net_pay"]), font_style: :bold, align: :right } ],
        [ "Paper check disbursements (#{totals['check_count'].to_i})", format_money(totals["check_disbursement_total"]) ],
        [ "Direct deposit disbursements (#{totals['direct_deposit_count'].to_i})", format_money(totals["direct_deposit_disbursement_total"]) ]
      ]

      if receipt.corrective_paycheck? || BigDecimal(totals["non_disbursed_adjustment"].to_s.presence || "0").nonzero?
        rows << [ "Non-disbursed adjustment", format_money(totals["non_disbursed_adjustment"]) ]
      end

      rows << [ "Employer taxes", format_money(totals["employer_taxes"]) ]
      rows << [ "Employer contributions", format_money(totals["employer_contributions"]) ]
      rows << [ { content: "Total payroll cost", font_style: :bold }, { content: format_money(totals["total_payroll_cost"]), font_style: :bold, align: :right } ]

      pdf.table(rows, width: pdf.bounds.width, column_widths: [ pdf.bounds.width - 140, 140 ], cell_style: {
        size: 8.5,
        padding: [ 4, 8, 4, 8 ],
        border_width: 0.5,
        border_color: BORDER_COLOR,
        text_color: TEXT_DARK
      }) do |table|
        table.row(0).background_color = HEADER_BG
        table.columns(1).align = :right
        table.row(7).background_color = ROW_ALT
        table.row(rows.length - 1).background_color = HEADER_BG
      end
      pdf.move_down 14
    end

    def render_approval_and_lifecycle(pdf)
      approval = data[:approval]
      lifecycle = data[:lifecycle]

      pdf.font_size(10.5) { pdf.text "Approval & Lifecycle Record", style: :bold, color: HEADER_COLOR }
      pdf.move_down 6

      approval_rows = [
        [ "Approval method", approval[:approval_method_label] ]
      ]
      approval_rows << [ "Review prepared by", "#{approval[:generated_by_name]}#{approval[:generated_at_chst] ? " (#{approval[:generated_at_chst]})" : ''}" ] if approval[:generated_by_name].present?
      approval_rows << [ "Approved by", "#{approval[:approved_by_name]}#{approval[:approved_at_chst] ? " (#{approval[:approved_at_chst]})" : ''}" ] if approval[:approved_by_name].present?
      if approval[:approval_recorded_by_name].present? && approval[:approval_recorded_by_name] != approval[:approved_by_name]
        approval_rows << [ "Approval recorded by", approval[:approval_recorded_by_name] ]
      end
      approval_rows << [ "Evidence reference", approval[:approval_evidence_reference] ] if approval[:approval_evidence_reference].present?

      pdf.table(approval_rows, width: pdf.bounds.width, column_widths: [ 145, pdf.bounds.width - 145 ], cell_style: {
        size: 8.5,
        padding: [ 4, 8, 4, 8 ],
        border_width: 0.5,
        border_color: BORDER_COLOR,
        text_color: TEXT_DARK
      }) do |table|
        table.columns(0).font_style = :bold
        table.columns(0).background_color = ROW_ALT
      end

      render_free_text_block(pdf, "Override reason", approval[:override_reason]) if approval[:override_reason].present?
      render_free_text_block(pdf, "Approval notes", approval[:approval_notes]) if approval[:approval_notes].present?

      pdf.move_down 10

      milestone_rows = [
        [
          { content: "Milestone", font_style: :bold },
          { content: "Actor", font_style: :bold },
          { content: "Timestamp (ChST)", font_style: :bold }
        ]
      ]

      if staff?
        calc = lifecycle[:calculated] || {}
        staff_app = lifecycle[:staff_approved] || {}
        client_app = lifecycle[:client_approved] || {}
        committed = lifecycle[:committed] || {}

        milestone_rows << [ "Calculated", calc[:actor_name].presence || "—", calc[:at_chst].presence || "—" ]
        milestone_rows << [ "Staff approved", staff_app[:actor_name].presence || "—", staff_app[:at_chst].presence || "—" ]
        milestone_rows << [
          "Client approval (#{approval[:approval_method_label]})",
          client_app[:approved_by_name].presence || "—",
          client_app[:at_chst].presence || "—"
        ]
        milestone_rows << [ "Committed", committed[:actor_name].presence || "—", committed[:at_chst].presence || "—" ]
      else
        client_app = lifecycle[:client_approved] || {}
        committed = lifecycle[:committed] || {}

        if approval[:approval_method] != "not_required"
          milestone_rows << [
            "Client approval (#{approval[:approval_method_label]})",
            client_app[:approved_by_name].presence || "—",
            client_app[:at_chst].presence || "—"
          ]
        end
        milestone_rows << [ "Committed", "Cornerstone Payroll", committed[:at_chst].presence || "—" ]
      end

      pdf.table(milestone_rows, width: pdf.bounds.width, column_widths: [ 180, 170, pdf.bounds.width - 350 ], cell_style: {
        size: 8.5,
        padding: [ 4, 8, 4, 8 ],
        border_width: 0.5,
        border_color: BORDER_COLOR,
        text_color: TEXT_DARK
      }) do |table|
        table.row(0).background_color = HEADER_BG
      end
    end

    def render_free_text_block(pdf, label, content)
      pdf.move_down 8
      pdf.font_size(8.5) do
        pdf.text label, style: :bold, color: TEXT_DARK
        pdf.move_down 2
        pdf.text content.to_s, color: TEXT_DARK, leading: 2
      end
    end

    def format_money(raw)
      amount = BigDecimal(raw.to_s.presence || "0").round(2)
      sign = amount.negative? ? "-" : ""
      whole, frac = format("%.2f", amount.abs).split(".")
      whole_with_commas = whole.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
      "#{sign}$#{whole_with_commas}.#{frac}"
    rescue ArgumentError
      "$0.00"
    end

    def format_date(iso)
      return "—" if iso.blank?

      Date.iso8601(iso.to_s).strftime("%b %-d, %Y")
    rescue ArgumentError
      iso.to_s
    end
  end
end
