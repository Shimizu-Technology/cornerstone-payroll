# frozen_string_literal: true

require "combine_pdf"
require "prawn"
require "prawn/table"

# The Preparer packet for one Tax return: a single unencrypted PDF a preparer
# feeds to their tax software's scan import (ProSeries Tax Scan & Import,
# GruntWorx, Drake's scan tools) or reads on a second monitor, instead of
# opening each upload in turn.
#
# A cover page (firm, client, tax year, return, preparer, masked contact
# details, the contents with page numbers, what was left out and what the
# return expects but nobody uploaded) comes first, then the return's clean
# documents in PreparerPacketOrder. PDFs are appended as they are; JPEG, PNG
# and WebP photos become one upright page each. Anything that can't be added
# (a Word or Excel file, a damaged or password-protected PDF, a file still
# waiting on its malware scan) is listed on the cover as "not included, open
# it in the app" and never fails the packet. Each document gets a bookmark.
#
# Built synchronously and held in memory, so it refuses (TooLarge) above
# MAX_SOURCE_BYTES of source files or MAX_PAGES pages; staff then download
# documents one by one. Only the vault copy of a clean file is ever read, and
# only if its SHA-256 still matches the upload.
module TaxReturns
  class PreparerPacket
    class TooLarge < StandardError; end

    MAX_SOURCE_BYTES = 150.megabytes
    MAX_PAGES = 300
    IMAGE_TYPES = %w[image/jpeg image/png image/webp].freeze
    IMAGE_MAX_EDGE = 2200
    TIME_ZONE = "Pacific/Guam"
    # A nine-digit SSN or ITIN (123-45-6789, 123 45 6789, 123456789) or EIN
    # (12-3456789) in a file name, description or contact field. A ZIP+4 or
    # phone number has a different shape and is left alone.
    TAXPAYER_ID = /(?<![\d-])(?:\d{3}(?<sep>[-\s])\d{2}\k<sep>(?<a>\d{4})|\d{5}(?<b>\d{4})|\d{2}-\d{3}(?<c>\d{4}))(?![\d-])/
    PAGE_WIDTH = 612
    PAGE_HEIGHT = 792
    MARGIN = 40
    INK = "1A1A2E"
    MUTED = "5A5A6E"
    RULE = "CCCCCC"
    RETURN_TYPE_LABELS = { "individual" => "Individual", "business" => "Business", "amended" => "Amended",
      "prior_year" => "Prior year", "extension" => "Extension", "notice" => "Notice response", "other" => "Other" }.freeze
    JURISDICTION_LABELS = { "guam" => "Guam (DRT)", "federal" => "Federal (IRS)", "both" => "Guam and federal",
      "other" => "Other agency" }.freeze
    RETURN_FILING_LABELS = { "not_filed" => "Not filed", "ready_to_file" => "Ready to file", "filed_drt" => "Filed with Guam DRT",
      "filed_irs" => "Filed with the IRS", "paper_filed" => "Paper filed", "accepted" => "Accepted", "rejected" => "Rejected" }.freeze
    FILING_STATUS_LABELS = { "single" => "Single", "married_filing_jointly" => "Married filing jointly",
      "married_filing_separately" => "Married filing separately", "head_of_household" => "Head of household",
      "qualifying_surviving_spouse" => "Qualifying surviving spouse" }.freeze
    # Income-source types and the packet group a matching upload lands in.
    SOURCE_GROUPS = { "w2" => "wages", "1099" => "1099", "1099_misc" => "1099", "1099_int" => "1099", "1099_div" => "1099",
      "1099_nec" => "1099", "1099_r" => "1099", "1099_ssa" => "1099", "social_security" => "1099",
      "retirement" => "1099" }.freeze
    SOURCE_LABELS = { "w2" => "W-2", "1099" => "1099", "1099_misc" => "1099-MISC", "1099_int" => "1099-INT",
      "1099_div" => "1099-DIV", "1099_nec" => "1099-NEC", "1099_r" => "1099-R", "1099_ssa" => "SSA-1099",
      "social_security" => "SSA-1099", "retirement" => "1099-R" }.freeze
    SOURCE_1099_TYPES = { "1099_misc" => "MISC", "1099_int" => "INT", "1099_div" => "DIV", "1099_nec" => "NEC",
      "1099_r" => "R", "1099_ssa" => "SSA", "social_security" => "SSA", "retirement" => "R" }.freeze
    NOT_CLEAN_REASONS = {
      "pending" => "Waiting on its malware scan",
      "not_scanned" => "Waiting on its malware scan",
      "error" => "Its malware scan failed; rescan it in the app",
      "infected" => "Its malware scan found a threat"
    }.freeze

    Entry = Struct.new(:document, :group, :status, :reason, :first_page, :page_count, :pdf, keyword_init: true) do
      def included? = status == :included
    end
    Result = Data.define(:pdf, :filename, :page_count, :included_count, :skipped_count, :excluded_count, :missing_count)

    def initialize(tax_return:, documents:, generated_by:, firm_name:, storage: TaxDocumentStorage.new, now: Time.current)
      @tax_return = tax_return
      @client = tax_return.tax_client
      @documents = documents.to_a
      @generated_by = generated_by
      @firm_name = firm_name
      @storage = storage
      @now = now
    end

    def self.mask_taxpayer_ids(text)
      text.to_s.gsub(TAXPAYER_ID) do
        match = Regexp.last_match
        "***-**-#{match[:a] || match[:b] || match[:c]}"
      end
    end

    def build
      entries = plan_entries
      check_source_size!(entries)
      entries.each { |entry| load_entry!(entry) if entry.status == :pending }
      document_pages = entries.select(&:included?).sum(&:page_count)
      raise TooLarge, "This packet would be #{document_pages} pages, over the #{MAX_PAGES}-page limit" if document_pages > MAX_PAGES

      missing = missing_items(entries)
      cover, cover_pages = render_cover_fitting(entries, missing)
      combined = assemble(cover, cover_pages, entries)
      included = entries.count(&:included?)
      Result.new(pdf: combined.to_pdf, filename: filename, page_count: cover_pages + document_pages, included_count: included,
        skipped_count: entries.count { |entry| entry.status == :skipped }, excluded_count: @excluded.size,
        missing_count: missing.size)
    end

    def filename
      name = [ @client.display_name, @tax_return.tax_year.to_s, "preparer packet" ].join(" ")
      safe = I18n.transliterate(name).gsub(/[^A-Za-z0-9 .-]/, "").squish.presence || "preparer packet"
      "#{safe.tr(' ', '-').downcase.first(120)}-return-#{@tax_return.id}.pdf"
    end

    private

    def plan_entries
      @excluded = @documents.select { |document| PreparerPacketOrder.excluded?(document) }
      PreparerPacketOrder.sort(@documents).map do |document|
        group = PreparerPacketOrder.group(PreparerPacketOrder.group_key(document))
        if !document.downloadable?
          Entry.new(document: document, group: group, status: :skipped,
            reason: NOT_CLEAN_REASONS.fetch(document.scan_status, "Not available yet"))
        elsif document.content_type != "application/pdf" && !IMAGE_TYPES.include?(document.content_type)
          Entry.new(document: document, group: group, status: :skipped, reason: "#{type_label(document)} can't go in a PDF")
        else
          Entry.new(document: document, group: group, status: :pending)
        end
      end
    end

    def check_source_size!(entries)
      bytes = entries.select { |entry| entry.status == :pending }.sum { |entry| entry.document.byte_size.to_i }
      return if bytes <= MAX_SOURCE_BYTES

      raise TooLarge, "This return's files add up to #{(bytes / 1.megabyte.to_f).round} MB, over the " \
                      "#{MAX_SOURCE_BYTES / 1.megabyte} MB packet limit"
    end

    def load_entry!(entry)
      document = entry.document
      pdf = @storage.with_tempfile(document.storage_key, prefix: TaxDocumentStorage::VAULT_PREFIX,
        max_bytes: document.byte_size) do |file|
        next nil unless file.size == document.byte_size && TaxDocumentStorage.sha256_io(file) == document.checksum_sha256

        bytes = file.read
        document.content_type == "application/pdf" ? parse_pdf(bytes) : image_pdf(bytes)
      end
      return skip(entry, "The stored file no longer matches the upload") if pdf.nil?
      return skip(entry, "The file has no pages") if pdf.pages.empty?

      # The packet carries its own bookmarks, one per document.
      pdf.outlines.clear
      entry.pdf = pdf
      entry.page_count = pdf.pages.size
      entry.status = :included
    rescue Unreadable
      skip(entry, "The file couldn't be read (it may be damaged or password-protected)")
    rescue TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError
      skip(entry, "The stored file couldn't be read")
    end

    class Unreadable < StandardError; end

    def skip(entry, reason)
      entry.status = :skipped
      entry.reason = reason
      entry
    end

    def parse_pdf(bytes)
      pdf = CombinePDF.parse(bytes, allow_optional_content: true)
      raise Unreadable if pdf.pages.empty?

      pdf
    rescue Unreadable
      raise
    rescue StandardError
      raise Unreadable
    end

    # One letter page with the photo upright and fitted inside the margins.
    def image_pdf(bytes)
      jpeg = upright_jpeg(bytes)
      document = Prawn::Document.new(page_size: "LETTER", margin: 24)
      document.image(StringIO.new(jpeg), fit: [ document.bounds.width, document.bounds.height ], position: :center,
        vposition: :center)
      CombinePDF.parse(document.render)
    rescue Unreadable
      raise
    rescue StandardError
      raise Unreadable
    end

    def upright_jpeg(bytes)
      require "vips"
      # thumbnail_buffer applies the photo's EXIF rotation and shrinks it
      # without decoding the full image first.
      image = Vips::Image.thumbnail_buffer(bytes, IMAGE_MAX_EDGE, height: IMAGE_MAX_EDGE, size: :down)
      image = image.flatten(background: [ 255, 255, 255 ]) if image.has_alpha?
      image = image.colourspace(:srgb) unless image.interpretation == :srgb || image.bands == 1
      image.jpegsave_buffer(Q: 85, strip: true)
    rescue LoadError, Vips::Error
      raise Unreadable
    end

    # The return's income sources (and a prior-year return the client said
    # they have) with no upload of that kind. A source matches an upload in
    # its group that names its payer first, then any other upload in the
    # group; what's left over is missing.
    def missing_items(entries)
      by_group = entries.group_by { |entry| entry.group.key }.transform_values { |list| list.map(&:document) }
      missing = []
      sources = @tax_return.income_sources.ordered.to_a.select { |source| SOURCE_GROUPS.key?(source.source_type) }
      sources.group_by { |source| SOURCE_GROUPS.fetch(source.source_type) }.each do |group, list|
        available = by_group.fetch(group, []).dup
        unmatched = list.reject do |source|
          match = available.find { |document| PreparerPacketOrder.search_text(document).downcase.include?(source.payer_name.downcase) }
          available.delete(match) if match
        end
        unmatched.reject! do |source|
          match = available.find { |document| fits_source?(source, document) }
          available.delete(match) if match
        end
        unmatched.each { |source| missing << "#{SOURCE_LABELS.fetch(source.source_type)} from #{source.payer_name}" }
      end
      if @client.has_prior_year_return && by_group.fetch("prior_return", []).empty?
        missing << "Prior-year return (the client said they have one)"
      end
      missing
    end

    # An upload that doesn't name the payer still counts for a source of its
    # kind: any wage statement for a W-2, and a 1099 of the same type (or of
    # no stated type) for a 1099.
    def fits_source?(source, document)
      wanted = SOURCE_1099_TYPES[source.source_type]
      return true if wanted.nil?

      type = PreparerPacketOrder.form_1099_type(document)
      type.nil? || type == wanted
    end

    # The cover's own length decides the documents' page numbers, so it's
    # drawn until the page count it assumed is the page count it took.
    def render_cover_fitting(entries, missing)
      assumed = 1
      4.times do
        bytes = render_cover(entries, missing, assumed)
        pages = CombinePDF.parse(bytes).pages.size
        return [ bytes, pages ] if pages == assumed

        assumed = pages
      end
      bytes = render_cover(entries, missing, assumed)
      [ bytes, CombinePDF.parse(bytes).pages.size ]
    end

    def render_cover(entries, missing, cover_pages)
      next_page = cover_pages + 1
      entries.select(&:included?).each do |entry|
        entry.first_page = next_page
        next_page += entry.page_count
      end

      pdf = PdfUnicodeFont.document(page_size: "LETTER", margin: [ MARGIN, MARGIN, MARGIN + 14, MARGIN ],
        info: { Title: "Preparer packet", Creator: "Cornerstone Tax" })
      pdf.fill_color INK
      draw_heading(pdf)
      draw_facts(pdf)
      draw_contents(pdf, entries)
      draw_not_included(pdf, entries)
      draw_missing(pdf, missing)
      draw_footer(pdf)
      pdf.render
    end

    def draw_heading(pdf)
      pdf.font_size(9) { pdf.text(@firm_name.to_s, color: MUTED, style: :bold) }
      pdf.font_size(20) { pdf.text("Preparer packet", style: :bold) }
      pdf.font_size(12) { pdf.text("#{@client.display_name.presence || 'Tax client'} · #{@tax_return.tax_year}") }
      pdf.move_down 8
      pdf.stroke_color RULE
      pdf.stroke_horizontal_rule
      pdf.move_down 8
    end

    def draw_facts(pdf)
      rows = [
        [ "Client", client_names ],
        [ "Tax year", @tax_return.tax_year.to_s ],
        [ "Return", return_label ],
        [ "Filing with", JURISDICTION_LABELS.fetch(@tax_return.jurisdiction, "Not set") ],
        [ "Filing status", FILING_STATUS_LABELS.fetch(@client.filing_status.to_s) { @client.filing_status.to_s.humanize.presence || "Not on file" } ],
        [ "Status", status_label ],
        [ "Preparer", person(@tax_return.assigned_to, @tax_return.legacy_assigned_actor_name) ],
        [ "Reviewer", person(@tax_return.reviewed_by, @tax_return.legacy_reviewed_actor_name) ],
        [ "Taxpayer ID", "Not stored in the app; see the ID documents in this packet" ],
        [ "Email", @client.email.presence || "Not on file" ],
        [ "Phone", @client.phone.presence || "Not on file" ],
        [ "Mailing address", @client.mailing_address.presence || "Not on file" ]
      ].map { |label, value| [ label, self.class.mask_taxpayer_ids(value) ] }
      pdf.table(rows, width: pdf.bounds.width, column_widths: { 0 => 110 },
        cell_style: { size: 9, borders: [], padding: [ 2, 4, 2, 0 ], inline_format: false }) do |table|
        table.column(0).font_style = :bold
        table.column(0).text_color = MUTED
      end
      pdf.move_down 12
    end

    def draw_contents(pdf, entries)
      section(pdf, "In this packet")
      included = entries.select(&:included?)
      if included.empty?
        pdf.font_size(9) { pdf.text("No documents could be added. Open them in the app.", color: MUTED) }
        pdf.move_down 10
        return
      end
      rows = [ %w[Pages Group Document Uploaded] ] + included.map do |entry|
        last = entry.first_page + entry.page_count - 1
        [ entry.first_page == last ? entry.first_page.to_s : "#{entry.first_page}–#{last}", entry.group.label,
          document_label(entry.document), uploaded_on(entry.document) ]
      end
      document_table(pdf, rows, { 0 => 50, 1 => 130, 3 => 70 })
    end

    def draw_not_included(pdf, entries)
      skipped = entries.reject(&:included?)
      return if skipped.empty? && @excluded.empty?

      section(pdf, "Not included — open these in the app")
      rows = [ %w[Group Document Why] ] +
        skipped.map { |entry| [ entry.group.label, document_label(entry.document), entry.reason ] } +
        @excluded.sort_by(&:id).map do |document|
          [ "Firm work product", document_label(document), "Draft and final returns stay out of the packet" ]
        end
      document_table(pdf, rows, { 0 => 110, 2 => 170 })
    end

    def draw_missing(pdf, missing)
      section(pdf, "Expected but not uploaded")
      text = missing.empty? ? "Nothing the return lists is missing." : missing.map { |item| "• #{item}" }.join("\n")
      pdf.font_size(9) { pdf.text(self.class.mask_taxpayer_ids(text), color: missing.empty? ? MUTED : INK) }
      pdf.move_down 10
    end

    def draw_footer(pdf)
      generated = @now.in_time_zone(TIME_ZONE).strftime("%b %-d, %Y %-I:%M %p ChST")
      by = @generated_by&.name.presence || "Tax staff"
      text = "Generated #{generated} by #{by} · Confidential taxpayer information"
      pdf.repeat(:all) do
        pdf.bounding_box([ 0, -6 ], width: pdf.bounds.width, height: 14) do
          pdf.font_size(7) { pdf.text(text, color: MUTED, align: :center) }
        end
      end
    end

    def section(pdf, title)
      pdf.font_size(11) { pdf.text(title, style: :bold) }
      pdf.move_down 4
    end

    def document_table(pdf, rows, widths)
      pdf.table(rows, header: true, width: pdf.bounds.width, column_widths: widths,
        cell_style: { size: 8, padding: [ 3, 4 ], border_color: RULE, inline_format: false }) do |table|
        table.row(0).font_style = :bold
        table.row(0).background_color = "F0F2F8"
      end
      pdf.move_down 12
    end

    def document_label(document)
      label = [ document.filename, document.description ].compact_blank.join(" — ")
      self.class.mask_taxpayer_ids(label)
    end

    def uploaded_on(document)
      document.created_at.in_time_zone(TIME_ZONE).strftime("%b %-d, %Y")
    end

    def client_names
      names = [ [ @client.first_name, @client.last_name ].compact_blank.join(" ").presence || @client.display_name ]
      names << @client.spouse_name if @client.spouse_name.present?
      names.compact_blank.join(" and ").presence || "Not on file"
    end

    def return_label
      type = RETURN_TYPE_LABELS.fetch(@tax_return.return_type, "Return")
      form = @tax_return.form_type
      form.present? && form != "general" ? "#{type} · Form #{form}" : type
    end

    def status_label
      [ @tax_return.stage&.name || "No stage yet", RETURN_FILING_LABELS.fetch(@tax_return.filing_status, nil) ].compact.join(" · ")
    end

    def person(user, legacy_name)
      user&.name.presence || legacy_name.presence || "Nobody yet"
    end

    def type_label(document)
      case document.content_type
      when /word/, "application/msword" then "A Word file"
      when /sheet|excel/ then "An Excel file"
      when "text/csv" then "A CSV file"
      when "text/plain" then "A text file"
      else "This file type"
      end
    end

    def assemble(cover_bytes, cover_pages, entries)
      combined = CombinePDF.new
      combined << CombinePDF.parse(cover_bytes)
      bookmarks = [ [ "Cover page", 0 ] ]
      entries.select(&:included?).each do |entry|
        bookmarks << [ "#{entry.group.label}: #{document_label(entry.document)}", entry.first_page - 1 ]
        combined << entry.pdf
      end
      raise TooLarge, "The packet came out with an unexpected page count" unless combined.pages.size == cover_pages + entries.select(&:included?).sum(&:page_count)

      add_outline(combined, bookmarks)
      combined.info[:Title] = "Preparer packet"
      combined
    end

    # One top-level bookmark per document, each opening its first page.
    def add_outline(combined, bookmarks)
      pages = combined.pages
      root = combined.outlines
      root.clear
      items = bookmarks.map do |title, index|
        { Title: title.first(200), Dest: [ { is_reference_only: true, referenced_object: pages.fetch(index) }, :Fit ] }
      end
      reference = ->(object) { { is_reference_only: true, referenced_object: object } }
      items.each_with_index do |item, index|
        item[:Parent] = reference.call(root)
        item[:Prev] = reference.call(items[index - 1]) if index.positive?
        item[:Next] = reference.call(items[index + 1]) if index < items.size - 1
      end
      root.update(Type: :Outlines, First: reference.call(items.first), Last: reference.call(items.last), Count: items.size)
    end
  end
end
