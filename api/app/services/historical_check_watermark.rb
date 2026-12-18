# frozen_string_literal: true

module HistoricalCheckWatermark
  def self.draw(pdf, x:, y:, width:)
    # Translucent red over the check face, with no backing fill, so the payee
    # and amount underneath stay readable while the warning stays obvious.
    pdf.save_graphics_state do
      pdf.stroke_color "A31818"
      pdf.fill_color "A31818"
      pdf.transparent(0.45) do
        pdf.line_width 2
        pdf.stroke_rectangle [ x + 6, y + 33 ], width - 12, 66
        pdf.text_box "HISTORICAL RECORD\nNOT NEGOTIABLE", at: [ x, y + 33 ], width:, height: 66,
          style: :bold, size: 23, align: :center, valign: :center
      end
    end
  end
end
