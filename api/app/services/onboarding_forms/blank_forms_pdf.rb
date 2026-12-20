# frozen_string_literal: true

module OnboardingForms
  # Print blank forms (onboarding spec v6 §3.4): a cover sheet listing the
  # chosen workers, then one blank official IRS form for each, so the office
  # can hand out paper in one go. Nothing is filled in: names appear only on
  # the cover sheet. The W-4 is the edition offered today; the W-9 is the
  # current revision.
  module BlankFormsPdf
    class Unavailable < StandardError; end

    MAX_PEOPLE = 100

    module_function

    def render(company:, employees:, form_kind:, today: PayrollBusinessClock.today)
      raise Unavailable, "Choose between 1 and #{MAX_PEOPLE} people." unless employees.size.between?(1, MAX_PEOPLE)

      template, label = template_for(form_kind, today)
      output = CombinePDF.new
      output << CombinePDF.parse(cover_sheet(company, employees, label, today))
      blank = CombinePDF.parse(File.binread(template))
      employees.size.times { output << CombinePDF.parse(blank.to_pdf) }
      output.to_pdf
    end

    def filename(form_kind, today: PayrollBusinessClock.today)
      "blank-#{form_kind == 'w9' ? 'w9' : 'w4'}-forms-#{today.iso8601}.pdf"
    end

    def template_for(form_kind, today)
      case form_kind.to_s
      when "w4"
        edition = W4FormEdition.offered_on(today).max_by(&:year)
        raise Unavailable, "No Form W-4 edition is offered today. Try again once the new year's form is registered." unless edition
        raise Unavailable, "The #{edition.year} Form W-4 file isn't available." unless File.exist?(edition.template_path)

        [ edition.template_path, "#{edition.year} Form W-4" ]
      when "w9"
        edition = W9FormEdition.current
        raise Unavailable, "The Form W-9 file isn't available." unless File.exist?(edition.template_path)

        [ edition.template_path, "Form W-9 (Rev. #{edition.revision})" ]
      else
        raise Unavailable, "Choose the W-4 or the W-9."
      end
    end

    def cover_sheet(company, employees, label, today)
      pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: [ 48, 54, 48, 54 ])
      pdf.text "#{company.name} — blank #{label}s", size: 16, style: :bold
      pdf.move_down 4
      pdf.text "Printed #{today.strftime('%B %-d, %Y')}. One blank form follows for each person below, in this order.", size: 10
      pdf.move_down 4
      pdf.text "Give each person their form. When it comes back signed, upload it on their employee page " \
        "and keep the paper for at least 4 years.", size: 10
      pdf.move_down 14
      rows = [ [ "#", "Name", "Given", "Returned" ] ] +
        employees.each_with_index.map { |employee, index| [ (index + 1).to_s, employee.display_name, "", "" ] }
      pdf.table(rows, header: true, width: pdf.bounds.width, column_widths: { 0 => 28, 2 => 70, 3 => 70 },
        cell_style: { size: 10, padding: [ 5, 6 ] }) do |table|
        table.row(0).font_style = :bold
        table.row(0).background_color = "F1F5F9"
      end
      DemoPdfFooter.draw_prawn_footer(pdf, company: company)
      pdf.render
    end
  end
end
