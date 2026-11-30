# frozen_string_literal: true

module QuarterlyComplianceOfficialForms
  MONTHS_BY_QUARTER = QuarterlyCompliancePacketBuilder::MONTHS_BY_QUARTER

  class BaseForm < OfficialPdfOverlay
    attr_reader :report, :fields

    def initialize(report:, template_path:, page_sizes:, fields: {}, demo: nil)
      @report = report.deep_symbolize_keys
      @fields = fields.to_h.deep_symbolize_keys
      @demo = demo.nil? ? @report.dig(:meta, :demo) == true : demo == true
      super(template_path: template_path, page_sizes: page_sizes)
    end

    private

    def draw_federal_draft_notice(pdf)
      pdf.fill_color "B42318"
      pdf.text_box("DRAFT — FOR REVIEW ONLY", at: [ 18, pdf.bounds.height - 8 ], width: pdf.bounds.width - 36,
        height: 12, size: 9, style: :bold, align: :center)
    end

    def draw_document_status(pdf, _page_number)
      pdf.fill_color "B42318"
      pdf.font("Helvetica-Bold") do
        pdf.text_box(
          "DRAFT — NOT FILED",
          at: [ 18, 18 ],
          width: pdf.bounds.width - 36,
          height: 12,
          size: 8,
          align: :center
        )
      end
      # Keep DRAFT at y=18 so SW-2's EMPLOYER'S SIGNATURE label is untouched;
      # draw the demo notice beneath it at ~y=7 (box 4..10pt).
      DemoPdfFooter.draw_overlay_footer(pdf, demo: @demo, y: 10, height: 6, font_size: 6.0)
    end

    def meta
      report.fetch(:meta)
    end

    def company_name
      fields[:company_name].presence || meta[:company_name].to_s
    end

    def ein
      fields[:ein].presence || meta[:ein].to_s
    end

    def year
      meta[:year].to_i
    end

    def quarter
      meta[:quarter].to_i
    end

    def quarter_end
      Date.parse(meta[:quarter_end].to_s)
    end

    def company_address_lines
      info = report.dig(:federal_941, :report, :employer_info) || {}
      [ info[:address].presence ].compact_blank
    end

    def company_address
      fields[:company_address].presence || company_address_lines.first.to_s
    end

    def company_address_line1
      fields[:company_address_line1].presence || meta[:company_address_line1].to_s.presence || company_address
    end

    def company_address_line2
      fields[:company_address_line2].presence || meta[:company_address_line2].to_s
    end

    def company_city
      fields[:company_city].presence || meta[:company_city].to_s
    end

    def company_state
      fields[:company_state].presence || meta[:company_state].to_s
    end

    def company_zip
      fields[:company_zip].presence || meta[:company_zip].to_s
    end

    def company_city_state
      [ company_city, company_state ].compact_blank.join(", ")
    end

    def line_value(key)
      fields.dig(:lines, key) || fields[key] || report.dig(:federal_941, :report, :lines, key)
    end

    def amount_fields(pdf, dollar_rect, cent_rect, value, size: 8.5)
      dollars, cents = money_parts(value)
      draw_text_box(pdf, dollar_rect, dollars, size: size, align: :right)
      draw_text_box(pdf, cent_rect, cents, size: size, align: :center)
    end
  end

  class Form941 < BaseForm
    TEMPLATE_PATH = Rails.root.join("lib/assets/irs_form_941_2026.pdf")
    PAGE_SIZE = [ 611.976, 791.968 ].freeze
    SUPPORTED_TAX_YEARS = [ 2026 ].freeze

    def self.template_status(tax_year)
      exact_year = case tax_year
      when Integer then tax_year
      when String then tax_year.to_i if tax_year.match?(/\A[0-9]{4}\z/)
      end
      available = SUPPORTED_TAX_YEARS.include?(exact_year)
      {
        available: available,
        supported_tax_years: SUPPORTED_TAX_YEARS,
        message: available ? nil : "Official Form 941 PDFs are available only for tax year #{SUPPORTED_TAX_YEARS.join(', ')}. For #{tax_year}, use the worksheet or reconciliation workbook and obtain the matching IRS Form 941 revision."
      }
    end

    def self.ensure_supported_tax_year!(tax_year)
      status = template_status(tax_year)
      raise OfficialPdfOverlay::TemplateUnavailableError, status[:message] unless status[:available]
    end

    HEADER = {
      ein_prefix: [ 153.281, 707.969, 197.504, 725.969 ],
      ein_suffix: [ 215.83, 707.969, 387.944, 725.969 ],
      name: [ 136.8, 683.968, 388.8, 701.968 ],
      trade_name: [ 115.2, 659.967, 388.8, 677.967 ],
      address: [ 79.2, 635.97, 388.8, 653.969 ],
      city: [ 79.2, 605.968, 266.4, 623.967 ],
      state: [ 273.6, 605.968, 309.6, 623.967 ],
      zip: [ 316.8, 605.968, 388.8, 623.967 ],
      quarters: [
        [ 424.8, 684.968, 434.8, 694.968 ],
        [ 424.8, 668.969, 434.8, 678.969 ],
        [ 424.8, 652.968, 434.8, 662.968 ],
        [ 424.8, 636.969, 434.8, 646.969 ]
      ]
    }.freeze

    LINE_RECTS = {
      line1_employee_count: [ [ 446.4, 483.966, 576.0, 497.967 ], nil ],
      line5a_ss_wages: [ [ 216.0, 389.966, 280.8, 403.967 ], [ 288.0, 389.966, 308.85, 403.967 ] ],
      line5a_ss_combined_tax: [ [ 352.8, 389.966, 417.6, 403.967 ], [ 424.8, 389.966, 445.65, 403.967 ] ],
      line5b_ss_tips: [ [ 216.0, 369.968, 280.8, 383.969 ], [ 288.0, 369.968, 308.85, 383.969 ] ],
      line5b_ss_tips_combined_tax: [ [ 352.8, 369.968, 417.6, 383.969 ], [ 424.8, 369.968, 445.65, 383.969 ] ],
      line5c_medicare_wages: [ [ 216.0, 349.967, 280.8, 363.968 ], [ 288.0, 349.967, 308.85, 363.968 ] ],
      line5c_medicare_combined_tax: [ [ 352.8, 349.967, 417.6, 363.968 ], [ 424.8, 349.967, 445.65, 363.968 ] ],
      line5d_add_medicare_wages: [ [ 216.0, 323.964, 280.8, 337.965 ], [ 288.0, 323.964, 308.85, 337.965 ] ],
      line5d_add_medicare_tax: [ [ 352.8, 323.964, 417.6, 337.965 ], [ 424.8, 323.964, 445.65, 337.965 ] ],
      line5e_total_ss_medicare: [ [ 446.4, 301.968, 547.2, 315.969 ], [ 554.4, 301.968, 575.25, 315.969 ] ],
      line6_total_taxes_before_adj: [ [ 446.4, 263.966, 547.2, 277.967 ], [ 554.4, 263.966, 575.25, 277.967 ] ],
      line7_adj_fractions_cents: [ [ 446.4, 244.966, 547.2, 258.967 ], [ 554.4, 244.966, 575.25, 258.967 ] ],
      line10_total_taxes_after_adj: [ [ 446.4, 187.967, 547.2, 201.968 ], [ 554.4, 187.967, 575.25, 201.968 ] ],
      line12_total_after_credits: [ [ 446.4, 149.968, 547.2, 163.969 ], [ 554.4, 149.968, 575.25, 163.969 ] ]
    }.freeze

    PAGE2 = {
      name: [ 36.0, 719.968, 286.999, 733.968 ],
      ein_prefix: [ 410.4, 719.968, 432.0, 733.968 ],
      ein_suffix: [ 438.0, 719.968, 487.6, 733.968 ],
      under_2500: [ 109.2, 674.97, 119.2, 684.97 ],
      monthly: [ 109.2, 625.971, 119.2, 635.971 ],
      semiweekly: [ 109.2, 510.969, 119.2, 520.969 ],
      month1: [ [ 230.4, 591.966, 331.2, 605.967 ], [ 338.4, 591.966, 359.25, 605.967 ] ],
      month2: [ [ 230.4, 569.966, 331.2, 583.967 ], [ 338.4, 569.966, 359.25, 583.967 ] ],
      month3: [ [ 230.4, 548.967, 331.2, 562.968 ], [ 338.4, 548.967, 359.25, 562.968 ] ],
      quarter_total: [ [ 230.4, 526.968, 331.2, 540.969 ], [ 338.4, 526.968, 359.25, 540.969 ] ]
    }.freeze

    def initialize(report:, fields: {}, demo: nil)
      self.class.ensure_supported_tax_year!(report.deep_symbolize_keys.dig(:meta, :year))
      super(report: report, fields: fields, template_path: TEMPLATE_PATH, page_sizes: [ PAGE_SIZE, PAGE_SIZE, PAGE_SIZE ], demo: demo)
    end

    private

    def prepare_template_page(page)
      # Reviewed values/checks are painted into page content. These static
      # drafts must not retain the source template's blank input widgets.
      page[:Annots]&.reject! do |annotation|
        (annotation[:referenced_object] || annotation)[:Subtype] == :Widget
      end
      page.delete(:Annots) if page[:Annots]&.empty?
    end

    def draw_document_status(pdf, page_number)
      super
      draw_federal_draft_notice(pdf)
    end

    def draw_page(pdf, page_number)
      case page_number
      when 1 then draw_page_one(pdf)
      when 2 then draw_page_two(pdf)
      end
    end

    def draw_page_one(pdf)
      draw_ein_digits(pdf, split_rect_horizontally(HEADER[:ein_prefix], 2) + split_rect_horizontally(HEADER[:ein_suffix], 7))
      draw_text_box(pdf, HEADER[:name], company_name, size: 9)
      draw_text_box(pdf, HEADER[:address], [ company_address_line1, company_address_line2 ].compact_blank.join(" "), size: 8)
      draw_text_box(pdf, HEADER[:city], company_city, size: 8)
      draw_text_box(pdf, HEADER[:state], company_state, size: 8, align: :center)
      draw_text_box(pdf, HEADER[:zip], company_zip, size: 8, align: :center)
      draw_checkbox(pdf, HEADER[:quarters][quarter - 1], true)

      LINE_RECTS.each do |key, rects|
        value = line_value(key)
        next if value.nil?

        if rects.last.nil?
          draw_text_box(pdf, rects.first, value, size: 8.5, align: :right)
        else
          amount_fields(pdf, rects.first, rects.last, value)
        end
      end
    end

    def draw_page_two(pdf)
      draw_text_box(pdf, PAGE2[:name], company_name, size: 8.5)
      draw_ein_digits(pdf, split_rect_horizontally(PAGE2[:ein_prefix], 2) + split_rect_horizontally(PAGE2[:ein_suffix], 7))

      box = report.dig(:federal_941, :deposit_schedule, :line16_box)
      %i[under_2500 monthly semiweekly].each_with_index do |key, index|
        draw_checkbox(pdf, PAGE2.fetch(key), box == index + 1)
      end
      return unless box == 2

      monthly = Array(report.dig(:federal_941, :deposit_schedule, :monthly_liabilities))
      monthly.first(3).each_with_index do |row, index|
        amount_fields(pdf, PAGE2.fetch(:"month#{index + 1}").first, PAGE2.fetch(:"month#{index + 1}").last, row[:total_liability])
      end
      amount_fields(pdf, *PAGE2[:quarter_total], monthly.sum(0.to_d) { |row| row[:total_liability].to_d })
    end

    def draw_ein_digits(pdf, rects)
      ein_digits(ein).each_with_index do |digit, index|
        draw_text_box(pdf, rects[index], digit, size: 7, align: :center, min_font_size: 5)
      end
    end
  end

  class ScheduleB < BaseForm
    TEMPLATE_PATH = Rails.root.join("lib/assets/irs_form_941_schedule_b.pdf")
    PAGE_SIZE = [ 610.976, 791.968 ].freeze

    EIN_RECTS = [
      [ 145.919, 683.968, 165.359, 701.968 ], [ 171.388, 683.968, 190.828, 701.968 ],
      [ 209.769, 683.968, 229.209, 701.968 ], [ 235.168, 683.968, 254.608, 701.968 ],
      [ 260.478, 683.968, 279.918, 701.968 ], [ 285.877, 683.968, 305.317, 701.968 ],
      [ 311.267, 683.968, 330.707, 701.968 ], [ 336.668, 683.968, 356.108, 701.968 ],
      [ 362.157, 683.968, 381.597, 701.968 ]
    ].freeze
    NAME_RECT = [ 130.6, 659.967, 380.6, 677.967 ].freeze
    YEAR_RECTS = [
      [ 145.919, 635.969, 165.359, 653.969 ], [ 171.388, 635.969, 190.828, 653.969 ],
      [ 196.747, 635.969, 216.187, 653.969 ], [ 222.239, 635.969, 241.679, 653.969 ]
    ].freeze
    QUARTERS = [
      [ 420.8, 672.966, 430.8, 682.966 ], [ 420.8, 654.966, 430.8, 664.966 ],
      [ 420.8, 636.966, 430.8, 646.966 ], [ 420.8, 618.966, 430.8, 628.966 ]
    ].freeze
    MONTH_DAY_STARTS = {
      1 => 15,
      2 => 79,
      3 => 143
    }.freeze
    MONTH_TOTAL_RECTS = {
      1 => [ [ 453.6, 499.968, 545.2, 515.967 ], [ 555.152, 499.968, 574.0, 515.967 ] ],
      2 => [ [ 453.6, 343.969, 545.2, 359.968 ], [ 554.4, 343.969, 574.0, 359.968 ] ],
      3 => [ [ 453.6, 187.97, 545.2, 203.969 ], [ 554.4, 187.97, 574.0, 203.969 ] ]
    }.freeze
    QUARTER_TOTAL = [ [ 453.6, 49.968, 545.2, 65.967 ], [ 554.4, 49.968, 574.0, 65.967 ] ].freeze

    def initialize(report:, fields: {}, demo: nil)
      super(report: report, fields: fields, template_path: TEMPLATE_PATH, page_sizes: [ PAGE_SIZE ], demo: demo)
    end

    def ensure_tied_out!(line12)
      actual_pay_dates = schedule_b_rows(report.dig(:federal_941, :deposit_schedule, :daily_liabilities)).pluck(:pay_date)
      rows = federal_daily_liability
      unless (rows.pluck(:pay_date) - actual_pay_dates).empty?
        raise ReportValidationError, "Schedule B liabilities must use actual wage-paid dates"
      end
      unless rows.sum(0.to_d) { |row| row[:amount] } == line12
        raise ReportValidationError, "Schedule B liabilities must total Form 941 line 12"
      end
    end

    private

    def draw_document_status(pdf, page_number)
      super
      draw_federal_draft_notice(pdf)
    end

    def draw_page(pdf, _page_number)
      ein_digits(ein).each_with_index { |digit, index| draw_text_box(pdf, EIN_RECTS[index], digit, size: 9, align: :center) }
      draw_text_box(pdf, NAME_RECT, company_name, size: 8.5)
      year.to_s.chars.each_with_index { |digit, index| draw_text_box(pdf, YEAR_RECTS[index], digit, size: 9, align: :center) }
      draw_checkbox(pdf, QUARTERS[quarter - 1], true)

      daily = federal_daily_liability
      monthly_totals = Hash.new(0.to_d)
      daily.each do |row|
        month_index = quarter_months.index(row[:month].to_i) + 1
        day = Date.parse(row[:pay_date].to_s).day
        monthly_totals[month_index] += row[:amount].to_d
        amount_fields(pdf, *day_rects(month_index, day), row[:amount], size: 7.5)
      end

      (1..3).each do |month_index|
        amount_fields(pdf, MONTH_TOTAL_RECTS[month_index].first, MONTH_TOTAL_RECTS[month_index].last, monthly_totals[month_index])
      end
      amount_fields(pdf, QUARTER_TOTAL.first, QUARTER_TOTAL.last, monthly_totals.values.sum)
    end

    def federal_daily_liability
      return schedule_b_rows(fields[:daily_liabilities]) if fields.key?(:daily_liabilities)

      schedule_b_rows(report.dig(:federal_941, :deposit_schedule, :daily_liabilities))
    end

    def schedule_b_rows(rows)
      Array(rows).map do |row|
        parsed = Date.iso8601(row[:pay_date].to_s)
        unless parsed.year == year && parsed.month.in?(quarter_months)
          raise ReportValidationError, "Schedule B liabilities must fall within the selected quarter"
        end

        amount = BigDecimal(row[:amount].to_s, exception: false)
        raise ReportValidationError, "Schedule B liabilities must be nonnegative amounts" unless amount&.finite? && amount >= 0

        { pay_date: parsed.iso8601, month: parsed.month, amount: amount.round(2) }
      end.group_by { |row| row[:pay_date] }.sort.map do |_date, daily_rows|
        daily_rows.first.merge(amount: daily_rows.sum { |row| row[:amount] })
      end
    end

    def quarter_months
      MONTHS_BY_QUARTER.fetch(quarter)
    end

    def day_rects(month_index, day)
      field_number = MONTH_DAY_STARTS.fetch(month_index) + ((day - 1) * 2)
      dollar_rect = schedule_b_rect_for_field(field_number)
      cent_rect = schedule_b_rect_for_field(field_number + 1)
      [ dollar_rect, cent_rect ]
    end

    def schedule_b_rect_for_field(field_number)
      # The IRS Schedule B daily liability grid is regular: each day has a
      # dollars box and a cents box. Coordinates mirror the official field grid.
      month_index = case field_number
      when 15..78 then 1
      when 79..142 then 2
      else 3
      end
      start = MONTH_DAY_STARTS.fetch(month_index)
      offset = field_number - start
      day_index = offset / 2
      is_cent = offset.odd?
      day = day_index + 1
      group = (day - 1) / 8
      row = (day - 1) % 8
      x_pairs = [
        [ 50.4, 108.0, 115.2, 134.8 ],
        [ 151.2, 208.8, 216.0, 235.6 ],
        [ 252.0, 309.6, 316.8, 336.4 ],
        [ 352.8, 410.4, 417.6, 437.2 ]
      ]
      y_top_by_month = { 1 => 539.968, 2 => 383.969, 3 => 227.967 }
      top = y_top_by_month.fetch(month_index) - (row * 18.0)
      bottom = top - 15.001
      left, right = if is_cent
        [ x_pairs[group][2], x_pairs[group][3] ]
      else
        [ x_pairs[group][0], x_pairs[group][1] ]
      end
      [ left, bottom, right, top ]
    end
  end

  class W1 < BaseForm
    TEMPLATE_PATH = Rails.root.join("lib/assets/guam_w1_quarterly_return.pdf")
    PAGE_SIZE = [ 618.0, 774.0 ].freeze

    HEADER = {
      name: [ 148.592834, 670.40686, 314.529297, 692.906677 ],
      quarter_end: [ 324.372986, 671.813049, 483.747009, 692.437927 ],
      trade_name: [ 148.592834, 640.875793, 314.998047, 662.43811 ],
      ein: [ 323.904266, 647.438232, 483.278259, 661.96936 ],
      address: [ 147.1866, 617.907166, 314.060577, 633.844543 ],
      city_state_zip: [ 323.904266, 618.375916, 486.559509, 633.375793 ]
    }.freeze
    TOTALS = {
      line1: [ 481.40329, 226.503357, 554.996582, 236.347046 ],
      line3: [ 483.278259, 203.065994, 555.465332, 213.378433 ],
      # Text1423's first widget in the official template (the field has two kids).
      line5: [ 482.809509, 181.503632, 554.059082, 190.878571 ]
    }.freeze
    MONTH_TOTAL_RECTS = {
      1 => [ 487.028259, 465.564362, 557.340332, 476.345551 ],
      2 => [ 485.622009, 361.033752, 556.402832, 372.752441 ],
      3 => [ 484.684509, 256.034424, 555.465332, 268.221832 ]
    }.freeze
    QUARTER_TOTAL_RECT = [ 484.215759, 243.846985, 555.465332, 255.096924 ].freeze
    # Exact AcroForm widget rectangles from the official W-1 template, ordered by day.
    DAY_RECTS = {
      1 => [
        [ 77.343277, 541.501404, 146.71785, 554.157532 ],
        [ 77.343277, 529.313965, 146.71785, 541.032654 ],
        [ 76.874527, 516.657776, 147.1866, 528.845215 ],
        [ 76.874527, 503.532867, 146.2491, 515.251526 ],
        [ 76.874527, 491.814209, 146.2491, 503.064117 ],
        [ 158.905273, 541.501404, 228.748596, 554.157532 ],
        [ 158.905273, 529.313965, 228.279846, 541.032654 ],
        [ 159.374023, 516.189026, 228.748596, 527.907715 ],
        [ 157.967773, 503.532867, 228.279846, 515.720276 ],
        [ 158.905273, 490.876709, 227.811081, 502.126648 ],
        [ 240.93602, 541.970154, 309.841827, 554.157532 ],
        [ 240.93602, 528.845215, 310.310577, 541.032654 ],
        [ 239.99852, 515.720276, 310.779327, 527.438965 ],
        [ 239.99852, 503.532867, 310.310577, 515.251526 ],
        [ 239.52977, 489.939209, 309.373077, 502.126648 ],
        [ 322.966766, 541.501404, 392.810089, 553.688782 ],
        [ 322.498016, 527.907715, 391.872589, 540.563904 ],
        [ 321.560516, 515.251526, 391.872589, 527.907715 ],
        [ 322.498016, 502.595367, 391.872589, 514.782776 ],
        [ 321.560516, 490.876709, 391.403839, 502.126648 ],
        [ 404.997498, 541.501404, 474.37207, 554.157532 ],
        [ 404.528748, 528.376465, 474.37207, 539.626404 ],
        [ 404.059998, 515.251526, 475.30957, 526.970215 ],
        [ 404.059998, 502.595367, 473.90332, 514.314087 ],
        [ 403.591248, 490.876709, 474.37207, 501.189148 ],
        [ 487.965729, 541.970154, 557.809082, 553.688782 ],
        [ 487.965729, 528.845215, 557.340332, 539.157654 ],
        [ 487.496979, 516.189026, 557.340332, 526.970215 ],
        [ 487.965729, 503.532867, 557.340332, 515.251526 ],
        [ 487.028259, 490.407959, 556.871582, 501.657898 ],
        [ 486.559509, 477.75177, 557.340332, 488.532959 ]
      ],
      2 => [
        [ 76.405777, 439.314514, 145.3116, 451.033203 ],
        [ 75.468292, 426.658356, 145.3116, 438.377045 ],
        [ 75.468292, 414.002197, 145.3116, 425.252106 ],
        [ 76.405777, 400.877258, 145.78035, 412.595947 ],
        [ 75.937042, 388.2211, 145.3116, 400.408508 ],
        [ 158.905273, 438.845764, 226.873596, 451.033203 ],
        [ 157.967773, 426.658356, 226.404846, 437.439545 ],
        [ 157.967773, 413.533447, 226.873596, 425.252106 ],
        [ 158.905258, 400.408508, 227.342346, 412.127197 ],
        [ 157.967773, 388.2211, 226.873596, 399.939758 ],
        [ 239.52977, 438.377045, 307.966858, 450.095703 ],
        [ 239.52977, 425.720856, 308.435608, 436.970795 ],
        [ 239.06102, 413.064697, 308.435608, 424.314606 ],
        [ 240.46727, 399.939758, 307.966858, 411.189697 ],
        [ 239.99852, 387.2836, 308.435608, 398.533539 ],
        [ 321.560516, 437.908295, 391.403839, 450.564453 ],
        [ 321.560516, 425.720856, 390.466339, 436.033295 ],
        [ 321.091766, 412.595947, 390.935089, 423.845856 ],
        [ 319.685516, 399.939758, 390.466339, 410.720947 ],
        [ 320.623016, 385.87735, 390.466339, 398.533539 ],
        [ 403.591248, 438.377045, 473.43457, 450.564453 ],
        [ 403.591248, 425.720856, 474.37207, 436.502045 ],
        [ 403.122528, 411.658447, 472.96582, 423.377136 ],
        [ 402.653778, 399.002289, 472.96582, 411.189667 ],
        [ 403.122528, 387.2836, 472.96582, 398.064789 ],
        [ 486.559509, 437.439545, 556.402832, 450.095703 ],
        [ 486.559509, 425.252106, 556.402832, 436.502045 ],
        [ 486.559509, 411.189697, 556.871582, 422.908386 ],
        [ 486.559509, 399.471008, 556.871582, 410.252197 ],
        [ 485.622009, 387.2836, 556.402832, 397.596039 ],
        [ 485.153259, 374.627441, 556.402832, 385.4086 ]
      ],
      3 => [
        [ 75.468292, 336.190155, 145.78035, 348.377594 ],
        [ 75.468292, 324.471497, 144.374115, 335.252686 ],
        [ 75.468292, 311.346558, 144.374115, 323.533997 ],
        [ 74.999542, 298.690399, 144.374115, 310.409088 ],
        [ 74.530792, 285.096741, 144.374115, 297.752899 ],
        [ 157.499023, 335.252686, 225.936111, 347.908844 ],
        [ 157.030289, 323.065247, 226.404846, 334.783936 ],
        [ 156.561539, 309.471588, 225.936111, 322.127747 ],
        [ 156.561539, 297.284149, 226.873596, 308.534088 ],
        [ 156.561539, 284.627991, 225.936111, 297.284149 ],
        [ 238.592285, 335.252686, 307.498108, 347.908844 ],
        [ 237.654785, 322.596497, 307.029358, 334.315186 ],
        [ 238.592285, 309.940338, 307.029358, 321.658997 ],
        [ 237.654785, 297.284149, 307.029358, 309.002838 ],
        [ 239.06102, 284.159241, 307.029358, 296.34668 ],
        [ 319.685516, 334.783936, 389.528839, 346.971344 ],
        [ 319.685516, 322.127747, 389.060089, 333.377686 ],
        [ 320.154266, 309.471588, 388.591339, 321.190247 ],
        [ 320.154266, 296.815399, 389.060089, 309.002838 ],
        [ 320.154266, 283.221741, 388.591339, 295.40918 ],
        [ 401.716278, 334.783936, 472.497101, 346.502594 ],
        [ 401.716278, 320.721497, 471.559601, 332.440186 ],
        [ 402.185028, 309.002838, 471.559601, 320.721527 ],
        [ 401.716278, 295.87793, 471.559601, 307.596588 ],
        [ 401.716278, 282.752991, 471.559601, 294.00293 ],
        [ 486.090759, 334.315186, 555.465332, 345.096375 ],
        [ 485.153259, 322.127747, 554.996582, 332.908936 ],
        [ 484.684509, 308.534088, 554.996582, 319.784027 ],
        [ 485.153259, 295.40918, 554.059082, 306.659088 ],
        [ 483.747009, 283.221741, 555.465332, 294.00293 ],
        [ 485.153259, 269.159332, 554.996582, 281.346771 ]
      ]
    }.freeze

    def initialize(report:, fields: {}, demo: nil)
      super(report: report, fields: fields, template_path: TEMPLATE_PATH, page_sizes: [ PAGE_SIZE ], demo: demo)
    end

    private

    def draw_page(pdf, _page_number)
      draw_text_box(pdf, HEADER[:name], company_name, size: 8)
      draw_text_box(pdf, HEADER[:quarter_end], quarter_end.strftime("%m/%d/%Y"), size: 8, align: :center)
      draw_text_box(pdf, HEADER[:ein], ein, size: 8, align: :center)
      draw_text_box(pdf, HEADER[:address], [ company_address_line1, company_address_line2 ].compact_blank.join(" "), size: 7.5)
      draw_text_box(pdf, HEADER[:city_state_zip], [ company_city_state, company_zip ].compact_blank.join(" "), size: 7.5)

      totals = Hash.new(0.0)
      w1_daily_liability.each do |row|
        month_index = quarter_months.index(row[:month]) + 1
        day = Date.parse(row[:pay_date].to_s).day
        totals[month_index] += row[:amount].to_f
        draw_text_box(pdf, w1_day_rect(month_index, day), money_string(row[:amount]), size: 6.8, align: :right)
      end

      total = if fields[:daily_liabilities].present? && fields[:total_guam_withholding].blank?
        totals.values.sum
      else
        fields[:total_guam_withholding].presence || report.dig(:w1, :total_guam_withholding).to_f
      end
      (1..3).each do |month_index|
        draw_text_box(pdf, MONTH_TOTAL_RECTS.fetch(month_index), money_string(totals[month_index]), size: 7, align: :right)
      end
      draw_text_box(pdf, QUARTER_TOTAL_RECT, money_string(total), size: 7, align: :right)
      draw_text_box(pdf, TOTALS[:line1], money_string(total), size: 7, align: :right)
      draw_text_box(pdf, TOTALS[:line3], money_string(total), size: 7, align: :right)
      # Depository receipts are not collected by this form workflow. Leave item4
      # blank and carry item3 to the balance due; item2 remains unchanged.
      draw_text_box(pdf, TOTALS[:line5], money_string(total), size: 7, align: :right)
    end

    def quarter_months
      MONTHS_BY_QUARTER.fetch(quarter)
    end

    def w1_daily_liability
      Array(fields[:daily_liabilities].presence || report.dig(:w1, :daily_liabilities)).map do |row|
        pay_date = row[:pay_date]
        parsed = Date.parse(pay_date.to_s)
        next unless parsed.month.in?(quarter_months)

        { pay_date: pay_date, month: parsed.month, amount: row[:amount].to_f }
      end.compact.sort_by { |row| row[:pay_date] }
    end

    def w1_day_rect(month_index, day)
      DAY_RECTS.fetch(month_index).fetch(day - 1)
    end
  end

  class Sw2 < BaseForm
    TEMPLATE_PATH = Rails.root.join("lib/assets/guam_sw2_quarterly_wage_report.pdf")
    PAGE_SIZE = [ 1008.0, 614.0 ].freeze
    EMPLOYEES_PER_PAGE = 11
    # Street and city/state widgets from the official SW-2, in employee-row order.
    ADDRESS_RECTS = [
      [ [ 365.627106, 400.873779, 520.627991, 416.498871 ], [ 364.377075, 384.623688, 521.252991, 397.748749 ] ],
      [ [ 365.002075, 367.748596, 520.002991, 380.873657 ], [ 363.127075, 350.248505, 521.877991, 363.373566 ] ],
      [ [ 365.002075, 333.998413, 521.877991, 347.123474 ], [ 365.627106, 318.373322, 522.502991, 332.123383 ] ],
      [ [ 365.002075, 300.873199, 521.877991, 315.873291 ], [ 364.002075, 283.998108, 524.002991, 298.998199 ] ],
      [ [ 363.752075, 268.373016, 521.877991, 282.123108 ], [ 364.377075, 252.122925, 521.877991, 266.498016 ] ],
      [ [ 364.377075, 235.872833, 522.502991, 250.24791 ], [ 363.752, 219.623, 523.128, 232.748 ] ],
      [ [ 365.627106, 202.12265, 520.627991, 217.747726 ], [ 364.877075, 186.497559, 523.627991, 200.247635 ] ],
      [ [ 365.002075, 170.247467, 521.877991, 182.747528 ], [ 364.377075, 153.37236, 523.127991, 165.872437 ] ],
      [ [ 365.002075, 136.497269, 522.502991, 150.247345 ], [ 364.377075, 119.622177, 522.502991, 133.997269 ] ],
      [ [ 365.627106, 102.747086, 522.502991, 117.122162 ], [ 365.627106, 85.871979, 521.877991, 99.622055 ] ],
      [ [ 365.627106, 70.871902, 523.752991, 84.621979 ], [ 366.252106, 52.746796, 523.752991, 67.746872 ] ]
    ].freeze
    ZIP_RECTS = [
      [ 526.877991, 400.873779, 625.628601, 415.873871 ],
      [ 526.252991, 367.748596, 625.003601, 385.873718 ],
      [ 526.252991, 335.248413, 624.378601, 348.998474 ],
      [ 526.253052, 302.12323, 625.003601, 317.748291 ],
      [ 525.002991, 268.998016, 626.253601, 284.623108 ],
      [ 526.252991, 236.497833, 625.628601, 253.37294 ],
      [ 528.378052, 203.37265, 624.628601, 220.872757 ],
      [ 528.128052, 170.247467, 625.003601, 187.122559 ],
      [ 526.252991, 137.122269, 626.253601, 153.997375 ],
      [ 526.877991, 102.747086, 627.503601, 120.247177 ],
      [ 527.503052, 70.246902, 625.00354, 88.997009 ]
    ].freeze

    # Exact FIT widget rectangles from the official SW-2 template, ordered by employee row.
    FIT_WITHHELD_RECTS = [
      [ 872.505005, 401.498779, 975.005554, 418.998871 ],
      [ 874.380005, 367.748596, 976.255615, 385.873688 ],
      [ 872.755005, 335.248413, 973.380554, 353.373505 ],
      [ 871.880005, 302.12323, 977.505615, 320.873322 ],
      [ 873.380005, 268.998016, 974.630554, 287.123138 ],
      [ 873.130005, 237.122849, 975.005554, 255.872955 ],
      [ 873.130005, 203.99765, 976.880615, 220.247742 ],
      [ 873.630005, 170.622452, 974.880615, 189.372559 ],
      [ 871.880005, 138.372284, 976.880615, 155.872375 ],
      [ 874.380005, 104.622086, 973.130554, 123.372192 ],
      [ 873.755005, 71.496902, 978.130615, 88.371994 ]
    ].freeze

    HEADER = {
      ein: [ 166.250946, 529.624512, 358.752045, 547.124634 ],
      quarter_end: [ 471.877716, 530.874512, 625.628601, 547.124573 ],
      name: [ 752.504272, 529.624512, 977.505615, 547.124634 ],
      address: [ 164.375946, 506.49939, 359.377045, 523.374512 ],
      city_state: [ 442.502533, 506.49939, 626.253601, 523.374512 ],
      phone: [ 753.754333, 505.24939, 976.255615, 523.999512 ],
      zip: [ 166.875961, 482.124237, 357.502045, 499.624359 ],
      employee_count: [ 215.001236, 459.624115, 343.751953, 477.124207 ],
      total_wages: [ 516.25293, 457.124115, 624.378601, 474.624207 ],
      total_withheld: [ 923.13031, 455.874084, 1001.880737, 473.999207 ],
      page_current: [ 781.254456, 588.374878, 812.504639, 607.749939 ],
      page_total: [ 831.879761, 588.999878, 873.130005, 607.749939 ]
    }.freeze

    def initialize(report:, fields: {}, demo: nil)
      symbolized_report = report.deep_symbolize_keys
      symbolized_fields = fields.to_h.deep_symbolize_keys
      @employee_pages = Array(symbolized_fields[:employees].presence || symbolized_report.dig(:swica, :employees)).each_slice(EMPLOYEES_PER_PAGE).to_a
      @employee_pages = [ [] ] if @employee_pages.empty?
      super(report: symbolized_report, fields: symbolized_fields, template_path: TEMPLATE_PATH, page_sizes: @employee_pages.map { PAGE_SIZE }, demo: demo)
    end

    def generate
      employee_pages.flatten.each do |row|
        PdfUnicodeFont.ensure_printable!(row[:name], label: "Employee", cjk: false)
        record = filing_employees[row[:employee_id].to_i]
        next unless record

        address = [ record.address_line1, record.address_line2, record.city, record.state ].compact_blank.join("\n")
        PdfUnicodeFont.ensure_printable!(address, label: "Employee address", cjk: false)
      end
      super(page_count: employee_pages.length)
    end

    private

    attr_reader :employee_pages

    def draw_page(pdf, page_number)
      draw_header(pdf, page_number)
      employee_pages[page_number - 1].each_with_index do |employee, index|
        draw_employee_row(pdf, employee, index)
      end
    end

    def draw_header(pdf, page_number)
      totals = swica_totals
      draw_text_box(pdf, HEADER[:ein], ein, size: 8)
      draw_text_box(pdf, HEADER[:quarter_end], quarter_end.strftime("%m/%d/%Y"), size: 8)
      draw_text_box(pdf, HEADER[:name], company_name, size: 8)
      draw_text_box(pdf, HEADER[:address], [ company_address_line1, company_address_line2 ].compact_blank.join(" "), size: 7.5)
      draw_text_box(pdf, HEADER[:city_state], company_city_state, size: 7.5)
      draw_text_box(pdf, HEADER[:zip], company_zip, size: 7.5)
      draw_text_box(pdf, HEADER[:employee_count], totals[:employee_count], size: 8, align: :center)
      draw_text_box(pdf, HEADER[:total_wages], money_string(totals[:total_wages]), size: 8, align: :right)
      draw_text_box(pdf, HEADER[:total_withheld], money_string(totals[:total_tax_withheld]), size: 8, align: :right)
      draw_text_box(pdf, HEADER[:page_current], page_number, size: 8, align: :center)
      draw_text_box(pdf, HEADER[:page_total], employee_pages.length, size: 8, align: :center)
    end

    def swica_totals
      employees = employee_pages.flatten
      return report.dig(:swica, :totals) || {} if fields[:employees].blank?

      {
        employee_count: employees.length,
        total_wages: employees.sum { |employee| employee[:swica_wages].to_f },
        total_tax_withheld: employees.sum { |employee| employee[:guam_withholding].to_f }
      }
    end

    def draw_employee_row(pdf, employee, index)
      y = 416.0 - (index * 33.0)
      draw_text_box(pdf, [ 36, y - 17, 164, y ], employee_ssn(employee), size: 7)
      draw_text_box(pdf, [ 168, y - 17, 360, y ], employee[:name], size: 7)
      draw_employee_address(pdf, employee, index)
      draw_text_box(pdf, [ 630, y - 17, 750, y ], employee[:status].to_s.first&.upcase || "A", size: 7, align: :center)
      draw_text_box(pdf, [ 754, y - 17, 870, y ], money_string(employee[:swica_wages]), size: 7, align: :right)
      draw_text_box(pdf, FIT_WITHHELD_RECTS.fetch(index), money_string(employee[:guam_withholding]), size: 7, align: :right)
    end

    def draw_employee_address(pdf, row, index)
      employee = filing_employees[row[:employee_id].to_i]
      return unless employee

      street_rect, city_rect = ADDRESS_RECTS.fetch(index)
      street = employee.address_line1.to_s.squish
      unit = employee.address_line2.to_s.squish
      # The SW-2 has its own ZIP column, so the city-state line stops at the state.
      city_line = [ employee.city, employee.state ].compact_blank.join(", ")
      combined_street = [ street, unit ].compact_blank.join(" ")
      if pdf.width_of(combined_street, size: 6) <= street_rect[2] - street_rect[0] - 3
        street = combined_street
      else
        # Reserve locality first; only the optional unit may lose text.
        available = city_rect[2] - city_rect[0] - 3 - pdf.width_of("; #{city_line}", size: 6)
        unit = fit_address_text(pdf, unit, available)
        city_line = [ unit.presence, city_line.presence ].compact.join("; ")
      end
      draw_address_line(pdf, street_rect, street)
      draw_address_line(pdf, city_rect, city_line)
      draw_address_line(pdf, ZIP_RECTS.fetch(index), employee.zip.to_s.squish)
    end

    def draw_address_line(pdf, rect, text)
      # Keep a readable floor and one line per widget. Exceptionally long
      # values get an ellipsis rather than disappearing or crossing a border.
      width = rect[2] - rect[0] - 3
      text = fit_address_text(pdf, text, width)
      size = 7.5
      size = [ size - 0.1, 6 ].max while size > 6 && pdf.width_of(text, size: size) > width
      draw_text_box(pdf, rect, text, size: size, min_font_size: 6)
    end

    def fit_address_text(pdf, text, width)
      return text if pdf.width_of(text, size: 6) <= width
      return "" if width < pdf.width_of("...", size: 6)

      text = text.dup
      text.chop! while text.present? && pdf.width_of("#{text}...", size: 6) > width
      "#{text}..."
    end

    def employee_ssn(employee)
      record = filing_employees[employee[:employee_id].to_i]
      return "" unless record&.valid_filing_ssn?

      digits = record.ssn_digits
      "#{digits[0, 3]}-#{digits[3, 2]}-#{digits[5, 4]}"
    end

    def filing_employees
      @filing_employees ||= begin
        employee_ids = employee_pages.flatten.filter_map { |employee| employee[:employee_id] }
        Employee.where(company_id: meta[:company_id], id: employee_ids).index_by(&:id)
      end
    end
  end
end
