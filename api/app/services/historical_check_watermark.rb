# frozen_string_literal: true

module HistoricalCheckWatermark
  def self.draw(pdf, x:, y:, width:)
    pdf.save_graphics_state do
      pdf.fill_color "FFFFFF"
      pdf.transparent(0.85) { pdf.fill_rectangle [ x, y + 33 ], width, 66 }
      pdf.fill_color "A31818"
      pdf.text_box "HISTORICAL RECORD\nNOT NEGOTIABLE", at: [ x, y + 33 ], width:, height: 66,
        style: :bold, size: 23, align: :center, valign: :center
    end
  end
end
