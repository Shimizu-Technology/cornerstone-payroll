# frozen_string_literal: true

require "pdf/reader"

# Page text laid out exactly as pdf-reader 2.15.1 laid it out.
#
# pdf-reader 2.17 and 2.18 fixed crafted-PDF hangs we need, but also changed
# how Page#text and Page#runs space, split and order text. Our readers (Revel
# reports, QuickBooks stubs, hours reports, our own pay stubs and footers)
# find figures by that spacing, and the digests PrintedFigures stored for
# posted stubs depend on the exact glyphs. A changed read of a client's
# number is worse than the bug, so app code reads text only through here,
# and reads it the way 2.15.1 did.
#
# The new parser still decodes the file (with its limits), and the new
# fonts and encodings still turn glyph codes into characters. What is kept
# from 2.15.1 is everything after that: where each glyph sits, which glyphs
# are dropped, how glyphs merge into runs, and the character grid of
# Page#text. spec/services/pdf_text_spec.rb pins this against digests taken
# with 2.15.1, and stops a pdf-reader upgrade until someone checks again.
module PdfText
  # The pdf-reader version this module was checked against. It reaches
  # into PageTextReceiver, so a new version must be checked again.
  CHECKED_PDF_READER_VERSION = "2.18.0"

  module_function

  # 2.15.1's page.runs(merge: false): one run per glyph, spaces dropped.
  def glyphs(page)
    receiver = Receiver.new(rotation(page))
    page.walk(receiver)
    crop = rectangles(page)[:CropBox]
    runs = receiver.glyphs.select { |run| crop.contains_xy?(run.x, run.y) }
    runs = runs.reject { |run| run.width == 0 }
    runs = exclude_redundant(runs)
    runs.reject { |run| run.text.to_s.empty? }
  end

  # 2.15.1's page.runs: neighbouring glyphs on a baseline merged into runs.
  def runs(page)
    in_order(glyphs(page).group_by { |run| run.y.to_i }.flat_map { |_, chars| merge(in_order(chars)) })
  end

  # 2.15.1's page.text.
  def text(page)
    Layout.new(runs(page), rectangles(page)[:MediaBox] || PDF::Reader::Rectangle.new(0, 0, 0, 0)).to_s
  end

  # Every page's text, joined as callers joined page.text before.
  def pages_text(reader, separator = "\n")
    reader.pages.map { |page| text(page) }.join(separator)
  end

  # 2.15.1 ignored a Rotate that wasn't exactly 0, 90, 180 or 270.
  def rotation(page)
    value = page.attributes[:Rotate].to_i
    [ 0, 90, 180, 270 ].include?(value) ? value : 0
  end

  # 2.15.1 rotated each box about its own corner.
  def rectangles(page)
    objects = page.objects
    attributes = page.attributes
    media = objects.deref_array_of_numbers(attributes[:MediaBox]) || []
    crop = objects.deref_array_of_numbers(attributes[:CropBox]) || media
    boxes = { MediaBox: media, CropBox: crop }.transform_values do |box|
      PDF::Reader::Rectangle.from_array(box)
    rescue ArgumentError => e
      raise PDF::Reader::MalformedPDFError, e.message
    end
    degrees = rotation(page)
    boxes.each_value { |box| box.apply_rotation(degrees) } if degrees > 0
    boxes
  end

  # Sorts equal items in the order they were drawn. 2.15.1 left ties to
  # Array#sort, which keeps that order on Linux (production) but not on a
  # Mac; on a rotated page most glyphs in a line tie.
  def in_order(items, &compare)
    compare ||= ->(a, b) { a <=> b }
    items.each_with_index.sort do |(a, a_index), (b, b_index)|
      order = compare.call(a, b)
      order.zero? ? a_index <=> b_index : order
    end.map(&:first)
  end

  def merge(chars)
    chars.each_with_object([]) do |char, merged|
      if merged.any? && merged.last.mergable?(char)
        merged[-1] = merged.last + char
      else
        merged << char
      end
    end
  end

  # 2.15.1's OverlappingRunsFilter: drop a glyph drawn again on top of the
  # same glyph (fake bold).
  def exclude_redundant(runs)
    events = runs.flat_map { |run| [ [ run.x, run ], [ run.endx, run ] ] }
    events = in_order(events) { |a, b| a.first <=> b.first }
    open = []
    excluded = []
    events.each do |x, run|
      if x == run.x
        excluded << run if open.any? do |other|
          other.text == run.text && x >= other.x && x <= other.endx &&
            other.intersection_area_percent(run) >= 0.5
        end
        open.push(run)
      else
        open.delete(run)
      end
    end
    runs - excluded
  end
  private_class_method :in_order, :merge, :exclude_redundant

  # 2.15.1's TextRun. Equality and sorting go by position, as they did there.
  class Run
    include Comparable

    attr_reader :x, :y, :width, :font_size, :text
    alias to_s text

    def initialize(x, y, width, font_size, text)
      @x = x
      @y = y
      @width = width
      @font_size = font_size
      @text = text
    end

    def <=>(other)
      if x == other.x && y == other.y then 0
      elsif y < other.y then 1
      elsif y > other.y then -1
      elsif x < other.x then -1
      elsif x > other.x then 1
      else 0
      end
    end

    def endx = @endx ||= x + width
    def endy = @endy ||= y + font_size
    def mean_character_width = width / text.size.to_f

    def mergable?(other)
      y.to_i == other.y.to_i && font_size == other.font_size && Range.new(endx - 3, endx + font_size).include?(other.x)
    end

    def +(other)
      raise ArgumentError, "#{other} cannot be merged with this run" unless mergable?(other)

      joined = (other.x - endx) < (font_size * 0.2) ? text + other.text : "#{text} #{other.text}"
      Run.new(x, y, other.endx - x, font_size, joined)
    end

    def intersect?(other)
      x <= other.endx && endx >= other.x && endy >= other.y && y <= other.endy
    end

    def intersection_area_percent(other)
      return 0 unless intersect?(other)

      dx = [ endx, other.endx ].min - [ x, other.x ].max
      dy = [ endy, other.endy ].min - [ y, other.y ].max
      (dx * dy).to_f / ((endx - x) * (endy - y))
    end

    def inspect = "#{text} w:#{width} f:#{font_size} @#{x},#{y}"
  end

  # Records glyphs the way 2.15.1's PageTextReceiver did: no run for a
  # space, no horizontal scaling in a glyph's width, word spacing on any
  # glyph that decodes to a space, a font size from the text matrix's
  # vertical scale, and no ActualText substitution. The parsing, operator
  # dispatch and limits stay pdf-reader's own.
  class Receiver < PDF::Reader::PageTextReceiver
    def initialize(rotation)
      super()
      @rotation = rotation
    end

    def glyphs = @characters

    private

    def internal_show_text(string)
      PDF::Reader::Error.validate_type_as_malformed(string, "string", String)
      raise PDF::Reader::MalformedPDFError, "current font is invalid" if @state.current_font.nil?

      @state.current_font.unpack(string).each do |glyph_code|
        x, y = rotate(*@state.trm_transform(0, 0))
        _, zero = @state.trm_transform(0, 0)
        _, one = @state.trm_transform(1, 1)
        font_size = (zero - one).abs.round(10)
        chars = @state.current_font.to_utf8(glyph_code)
        glyph_width = @state.current_font.glyph_width_in_text_space(glyph_code)
        @characters << Run.new(x, y, glyph_width * font_size, font_size, chars) unless chars == " "
        @state.process_glyph_displacement(glyph_width, 0, chars == " ")
      end
    end

    def rotate(x, y)
      case @rotation
      when 90 then [ y, -x ]
      when 180 then [ -x, -y ]
      when 270 then [ -y, x ]
      else [ x, y ]
      end
    end
  end

  # 2.15.1's PageLayout: runs placed on a character grid sized from the
  # page's mean font size and median glyph width. 2.15.1 had no bound on that
  # grid, so a page of tiny glyphs on a huge MediaBox could ask for gigabytes.
  # 2.18 caps it at 2,000 rows and columns by squeezing the grid, which would
  # change the text; a page that needs more is refused here instead. Real
  # pages are far below it (a letter page of 4 pt Courier is about 200 rows
  # by 270 columns).
  class Layout
    DEFAULT_FONT_SIZE = 12
    MAX_GRID_SIZE = 2_000

    def initialize(runs, mediabox)
      @runs = runs
      @mediabox = mediabox
      @mean_font_size = mean(runs.map(&:font_size)) || DEFAULT_FONT_SIZE
      @mean_font_size = DEFAULT_FONT_SIZE if @mean_font_size == 0
      @median_glyph_width = median(runs.map(&:mean_character_width)) || 0
      @x_offset = runs.map(&:x).min || 0
      lowest_y = runs.map(&:y).min || 0
      @y_offset = lowest_y > 0 ? 0 : lowest_y
    end

    def to_s
      return "" if @runs.empty? || row_count == 0
      unless [ row_count, col_count ].all? { |count| count.is_a?(Integer) && count.between?(1, MAX_GRID_SIZE) }
        raise PDF::Reader::MalformedPDFError, "page text grid is too large"
      end

      page = Array.new(row_count) { " " * col_count }
      @runs.each do |run|
        x_pos = ((run.x - @x_offset) / col_multiplier).round
        y_pos = row_count - ((run.y - @y_offset) / row_multiplier).round
        if y_pos <= row_count && y_pos >= 0 && x_pos <= col_count && x_pos >= 0
          page[y_pos - 1][Range.new(x_pos, x_pos + run.text.length - 1)] = String.new(run.text)
        end
      end
      interesting_rows(page).map(&:rstrip).join("\n")
    end

    private

    def interesting_rows(rows)
      lengths = rows.map { |row| row.strip.length }
      return [] if lengths.all?(&:zero?)

      first = lengths.index { |length| length > 0 }
      last = lengths.size - lengths.reverse.index { |length| length > 0 }
      rows[first, last - first]
    end

    def row_count = @row_count ||= grid_count(@mediabox.height / @mean_font_size)
    def col_count = @col_count ||= grid_count((@mediabox.width / @median_glyph_width) * 1.05)
    def row_multiplier = @row_multiplier ||= @mediabox.height.to_f / row_count.to_f
    def col_multiplier = @col_multiplier ||= @mediabox.width.to_f / col_count.to_f

    # 2.15.1 called Float#floor here, which raises FloatDomainError on a
    # page with no glyph width; that is a malformed page, not a crash.
    def grid_count(value)
      value.to_f.finite? ? value.floor : raise(PDF::Reader::MalformedPDFError, "page text grid is too large")
    end

    def mean(values)
      values.empty? ? 0 : values.inject(0) { |sum, value| sum + value } / values.size.to_f
    end

    def median(values)
      values.empty? ? 0 : values.sort[(values.size * 0.5).floor]
    end
  end
end
