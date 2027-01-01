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
# Built synchronously and held in memory inside one web request, so it refuses
# (TooLarge) above MAX_DOCUMENTS files, MAX_SOURCE_BYTES of source files,
# MAX_PAGES document pages or BUILD_SECONDS of work; staff then download
# documents one by one. The page and time limits are checked as each document
# is added, so an oversized packet stops reading files as soon as it's over.
#
# Only the vault copy of a clean file is ever read, only if it belongs to this
# return, sits under this organization's vault prefix, and its SHA-256 still
# matches the upload. Every piece of client-supplied text drawn into the PDF
# (cover, contents, lists, bookmarks) goes through mask_taxpayer_ids first.
#
# Everything it needs from the database is read in initialize, so build runs
# no queries and can run outside the request's Tax scope.
module TaxReturns
  class PreparerPacket
    class TooLarge < StandardError; end

    # Sized for one Puma process (no forked workers, three threads) and
    # Render's ~100 s request timeout. CombinePDF holds a parsed PDF as Ruby
    # objects several times the file's size, so 60 MB of sources is a few
    # hundred MB at peak; that still fits one full-size 50 MB upload.
    MAX_SOURCE_BYTES = 60.megabytes
    MAX_DOCUMENTS = 60
    # Rows the cover may list (included, not included and firm work product
    # together), so a return of hundreds of Word files can't make an
    # unbounded cover.
    MAX_COVER_ROWS = 200
    # Pages of the documents themselves; the cover doesn't count.
    MAX_PAGES = 300
    # Leaves time for the cover, the final render and the transfer. Checked
    # between steps, and enforced with Timeout around the pure-Ruby steps
    # (PDF parse, merge, cover, final render) so one slow file can't run past
    # it. A vault read gets the time left too: TaxDocumentStorage#with_tempfile
    # stops the download when it runs out (the half-written tempfile is
    # discarded, and the AWS SDK drops an interrupted connection instead of
    # pooling it). libvips isn't wrapped (interrupting a C extension mid-call
    # isn't safe); the photo header and pixel caps bound it instead.
    BUILD_SECONDS = 45
    # Builds one process may run at once. Production runs one Puma process
    # with three threads, so a second overlapping build could leave one
    # thread for every other request of every tenant. The controller takes a
    # slot with try_acquire (never waits) and refuses when none is free.
    MAX_CONCURRENT_BUILDS = 1
    BUILD_SLOTS = Concurrent::Semaphore.new(MAX_CONCURRENT_BUILDS)
    IMAGE_TYPES = %w[image/jpeg image/png image/webp].freeze
    IMAGE_MAX_EDGE = 2200
    # A photo is refused (listed as not included) before it's decoded if its
    # header claims more than this: well above a 48 MP phone camera, well
    # below a decompression bomb.
    IMAGE_MAX_SOURCE_EDGE = 12_000
    IMAGE_MAX_SOURCE_PIXELS = 50_000_000
    IMAGE_LOADERS = %w[jpegload_buffer pngload_buffer webpload_buffer].freeze
    TIME_ZONE = "Pacific/Guam"
    # A nine-digit SSN or ITIN (123-45-6789, 123 45 6789, 123_45_6789,
    # 123456789) or EIN (12-3456789, 12 3456789, 12_3456789) anywhere in a
    # file name, description or contact field, even against letters or
    # hyphens ("W-2-123-45-6789.pdf", "ein-12-3456789"). A separator is an
    # ASCII hyphen, whitespace or underscore, a no-break space, or a Unicode
    # hyphen, dash or minus (U+2010 to U+2015, U+2212), as pasted from a word
    # processor. Up to three separators in a row count as one gap
    # ("123  45  6789"); the run is bounded so the pattern can't backtrack
    # badly. Only another digit ends the match early, so a ZIP+4
    # (96910-0100), phone number (671-555-0100) or ISO date (2026-12-20) has
    # a different shape and is left alone, with doubled separators too.
    TAXPAYER_ID_SEPARATOR = "[-\\s_\u00A0\u2010-\u2015\u2212]"
    TAXPAYER_ID_GAP = "#{TAXPAYER_ID_SEPARATOR}{1,3}"
    TAXPAYER_ID = /(?<!\d)(?:\d{3}#{TAXPAYER_ID_GAP}\d{2}#{TAXPAYER_ID_GAP}(?<a>\d{4})|\d{5}(?<b>\d{4})|\d{2}#{TAXPAYER_ID_GAP}\d{3}(?<c>\d{4}))(?!\d)/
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

    Entry = Struct.new(:document, :group, :status, :reason, :first_page, :page_count, keyword_init: true) do
      def included? = status == :included
    end
    # included_document_ids: ids only (never names), so the controller can
    # check each is still live before it sends the bytes.
    Result = Data.define(:pdf, :filename, :page_count, :included_count, :skipped_count, :excluded_count, :missing_count,
      :included_document_ids)

    class Unreadable < StandardError; end
    # A photo refused before decoding; the message is the cover's reason.
    class ImageRefused < StandardError; end

    def initialize(tax_return:, documents:, generated_by:, firm_name:, storage: TaxDocumentStorage.new, now: Time.current)
      @tax_return = tax_return
      @client = tax_return.tax_client
      @documents = documents.to_a.select { |document| belongs_to_return?(document) }
      @generated_by = generated_by
      @firm_name = firm_name
      @storage = storage
      @now = now
      # Read now, inside the caller's Tax scope, so build needs no queries.
      @income_sources = tax_return.income_sources.ordered.to_a
      @preparer = person(tax_return.assigned_to, tax_return.legacy_assigned_actor_name)
      @reviewer = person(tax_return.reviewed_by, tax_return.legacy_reviewed_actor_name)
      @stage_name = tax_return.stage&.name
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
      @deadline = monotonic_now + BUILD_SECONDS
      documents_pdf = CombinePDF.new
      document_pages = 0
      entries.each do |entry|
        next unless entry.status == :pending

        check_time!
        pdf = load_pdf(entry)
        next if pdf.nil?

        # The page count is known once it's parsed, so an over-limit file is
        # refused before it's merged.
        raise TooLarge, "This packet would be over #{MAX_PAGES} pages" if document_pages + pdf.pages.size > MAX_PAGES

        within_budget { append!(documents_pdf, entry, pdf) }
        next unless entry.included?

        document_pages += entry.page_count
        raise TooLarge, "This packet would be over #{MAX_PAGES} pages" if document_pages > MAX_PAGES
      end

      missing = missing_items(entries)
      bytes, cover_pages = within_budget do
        cover, pages = render_cover_fitting(entries, missing)
        [ assemble(cover, pages, documents_pdf, entries).to_pdf, pages ]
      end
      included = entries.select(&:included?)
      Result.new(pdf: bytes, filename: filename, page_count: cover_pages + document_pages, included_count: included.size,
        skipped_count: entries.count { |entry| entry.status == :skipped }, excluded_count: @excluded.size,
        missing_count: missing.size, included_document_ids: included.map { |entry| entry.document.id })
    end

    # No client name: a download's file name lands in browser history, the
    # Downloads folder and the tax software's import list, and a name typed
    # by staff or a client could carry an ID. The year and return number are
    # enough to find the return in the app.
    def filename
      "preparer-packet-#{Integer(@tax_return.tax_year)}-return-#{Integer(@tax_return.id)}.pdf"
    end

    private

    # Defense in depth behind the controller's scope: a document from
    # another organization or return, or a deleted one, is dropped (never
    # named on the cover, since it isn't this return's). This return's own
    # live row whose stored key is outside this organization's vault is never
    # read but is listed as not included, so the cover still accounts for
    # every document the app counts. Each case is reported as a bug to look
    # at. Dropping or skipping rather than failing keeps one bad row from
    # blocking every packet for the return.
    def belongs_to_return?(document)
      reason = if document.organization_id != @tax_return.organization_id then "organization"
      elsif document.tax_return_id != @tax_return.id then "tax_return"
      elsif document.deleted? then "deleted"
      elsif foreign_storage_key?(document) then "storage_key"
      end
      return true if reason.nil?

      report_refused(document, reason)
      reason == "storage_key"
    end

    def foreign_storage_key?(document)
      document.storage_key.present? && !document.storage_key.start_with?(vault_prefix)
    end

    def report_refused(document, reason)
      PayrollTelemetry.log(:warn, "tax_preparer_packet_document_refused", tax_return_id: @tax_return.id,
        tax_return_document_id: document.id, reason: reason)
      Rails.error.report(Error.new("Preparer packet refused a document (#{reason})"), handled: true,
        context: { tax_return_id: @tax_return.id, tax_return_document_id: document.id, reason: reason })
    end

    # Reported, not raised: carries the refusal to the error tracker.
    class Error < StandardError; end

    def vault_prefix
      "#{TaxDocumentStorage::VAULT_PREFIX}org/#{Integer(@tax_return.organization_id)}/"
    end

    def plan_entries
      @excluded = @documents.select { |document| PreparerPacketOrder.excluded?(document) }
      PreparerPacketOrder.sort(@documents).map do |document|
        group = PreparerPacketOrder.group(PreparerPacketOrder.group_key(document))
        if foreign_storage_key?(document)
          Entry.new(document: document, group: group, status: :skipped, reason: "The stored file couldn't be read")
        elsif !document.downloadable?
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
      if entries.size + @excluded.size > MAX_COVER_ROWS
        raise TooLarge, "This return has #{entries.size + @excluded.size} files, over the #{MAX_COVER_ROWS}-file packet limit"
      end

      pending = entries.select { |entry| entry.status == :pending }
      if pending.size > MAX_DOCUMENTS
        raise TooLarge, "This return has #{pending.size} files to add, over the #{MAX_DOCUMENTS}-file packet limit"
      end

      bytes = pending.sum { |entry| entry.document.byte_size.to_i }
      return if bytes <= MAX_SOURCE_BYTES

      raise TooLarge, "This return's files add up to #{(bytes / 1.megabyte.to_f).round} MB, over the " \
                      "#{MAX_SOURCE_BYTES / 1.megabyte} MB packet limit"
    end

    TOO_SLOW = "This packet is taking too long to put together"

    def check_time!
      raise TooLarge, TOO_SLOW unless remaining_seconds.positive?
    end

    def remaining_seconds
      @deadline - monotonic_now
    end

    # Runs a pure-Ruby step under the time left in the build budget. No
    # custom error class for Timeout: inside the block it then raises
    # Timeout::ExitException (an Exception, not a StandardError), so the
    # `rescue => e` and bare rescues inside CombinePDF and Prawn can't
    # swallow it or turn it into a parse error; it comes out here as
    # Timeout::Error. The time left is read once: a deadline crossed between
    # two reads would give Timeout 0 (no limit) or a negative (ArgumentError).
    def within_budget(&)
      remaining = remaining_seconds
      raise TooLarge, TOO_SLOW unless remaining.positive?

      Timeout.timeout(remaining, &)
    rescue Timeout::Error
      raise TooLarge, TOO_SLOW
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # The document parsed as a PDF with no bookmarks of its own, or nil once
    # it's been marked skipped.
    def load_pdf(entry)
      document = entry.document
      pdf = @storage.with_tempfile(document.storage_key, prefix: TaxDocumentStorage::VAULT_PREFIX,
        max_bytes: document.byte_size, read_timeout: [ remaining_seconds, 0 ].max) do |file|
        next :mismatch unless file.size == document.byte_size && TaxDocumentStorage.sha256_io(file) == document.checksum_sha256

        bytes = file.read
        document.content_type == "application/pdf" ? within_budget { parse_pdf(bytes) } : image_pdf(bytes)
      end
      return skipped(entry, "The stored file no longer matches the upload") if pdf == :mismatch
      return skipped(entry, "The file has no pages") if pdf.pages.empty?

      # The packet carries its own bookmarks, one per document.
      pdf.outlines.clear
      pdf
    rescue TaxDocumentStorage::ReadTimedOut
      raise TooLarge, TOO_SLOW
    rescue ImageRefused => error
      skipped(entry, error.message)
    rescue Unreadable
      skipped(entry, "The file couldn't be read (it may be damaged or password-protected)")
    rescue TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError
      skipped(entry, "The stored file couldn't be read")
    end

    # Marks the entry skipped and returns nil, for load_pdf.
    def skipped(entry, reason)
      skip(entry, reason)
      nil
    end

    # Adds one document's pages to the documents-only PDF. A file CombinePDF
    # can't merge is listed as not included; CombinePDF inserts the pages as
    # its last step, so a failure leaves the earlier documents as they were.
    def append!(documents_pdf, entry, pdf)
      before = documents_pdf.pages.size
      begin
        documents_pdf << pdf
      rescue StandardError, SystemStackError
        raise unless documents_pdf.pages.size == before

        return skip(entry, "The file couldn't be added to the packet")
      end
      entry.page_count = documents_pdf.pages.size - before
      entry.status = :included
      entry
    end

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
    rescue StandardError, SystemStackError
      # SystemStackError: a deeply nested or self-referencing object tree.
      raise Unreadable
    end

    # One letter page with the photo upright and fitted inside the margins.
    def image_pdf(bytes)
      jpeg = upright_jpeg(bytes)
      document = PdfUnicodeFont.document(cjk: false, page_size: "LETTER", margin: 24)
      document.image(StringIO.new(jpeg), fit: [ document.bounds.width, document.bounds.height ], position: :center,
        vposition: :center)
      CombinePDF.parse(document.render)
    rescue Unreadable, ImageRefused
      raise
    rescue StandardError
      raise Unreadable
    end

    IMAGE_SIGNATURES = [ "\xFF\xD8\xFF".b, "\x89PNG\r\n\x1A\n".b ].freeze

    def upright_jpeg(bytes)
      require "vips"
      check_image_header!(bytes)
      # thumbnail_buffer applies the photo's EXIF rotation and shrinks it
      # without decoding the full image first.
      image = Vips::Image.thumbnail_buffer(bytes, IMAGE_MAX_EDGE, height: IMAGE_MAX_EDGE, size: :down)
      image = image.flatten(background: [ 255, 255, 255 ]) if image.has_alpha?
      image = image.colourspace(:srgb) unless image.interpretation == :srgb || image.bands == 1
      image.jpegsave_buffer(Q: 85, strip: true)
    rescue LoadError, Vips::Error
      raise Unreadable
    end

    # Reads only the header (as WebsiteMediaStorage and
    # TenantLogoVariantGenerator do) and refuses anything but a JPEG, PNG or
    # WebP, or one whose stated size would stall the worker when decoded.
    def check_image_header!(bytes)
      webp = bytes.byteslice(0, 4) == "RIFF".b && bytes.byteslice(8, 4) == "WEBP".b
      unless webp || IMAGE_SIGNATURES.any? { |signature| bytes.start_with?(signature) }
        raise ImageRefused, "This image type can't go in a PDF"
      end

      header = Vips::Image.new_from_buffer(bytes, "", access: :sequential, fail_on: :error)
      raise ImageRefused, "This image type can't go in a PDF" unless IMAGE_LOADERS.include?(header.get("vips-loader"))

      width = header.width
      height = header.height
      return if width.positive? && height.positive? && width <= IMAGE_MAX_SOURCE_EDGE && height <= IMAGE_MAX_SOURCE_EDGE &&
        width * height <= IMAGE_MAX_SOURCE_PIXELS

      raise ImageRefused, "The photo is too large to add (#{width} by #{height} pixels)"
    end

    # The return's income sources (and a prior-year return the client said
    # they have) with no upload of that kind. An infected upload doesn't
    # count: the client has to send a clean copy.
    #
    # Sources and uploads are matched in tiers across every source in a
    # group, and each tier finishes before the next starts:
    #   1. an upload of the source's 1099 type that names its payer,
    #   2. an upload of that type naming any payer,
    #   3. an untyped upload that names the payer,
    #   4. any compatible upload left.
    # So a typed upload is never spent on a source a looser upload could
    # cover ("1099 Sample Bank.pdf" goes to the DIV once "1099-INT.pdf" has
    # taken the INT). The trade-off: an upload can still be credited to a
    # source it doesn't really belong to when two sources compete for one
    # loose file, so "missing" can under-count, never over-count, against
    # the uploads staff can see. W-2s have no type, so only tiers 3 and 4
    # apply to them.
    def missing_items(entries)
      usable = entries.reject { |entry| entry.document.scan_status == "infected" }
      by_group = usable.group_by { |entry| entry.group.key }.transform_values { |list| list.map(&:document) }
      missing = []
      sources = @income_sources.select { |source| SOURCE_GROUPS.key?(source.source_type) }
      sources.group_by { |source| SOURCE_GROUPS.fetch(source.source_type) }.each do |group, list|
        available = by_group.fetch(group, []).dup
        unmatched = list.dup
        MATCH_TIERS.each do |tier|
          unmatched.reject! do |source|
            match = available.find { |document| match_tier?(tier, source, document) }
            available.delete(match) if match
          end
        end
        unmatched.each { |source| missing << "#{SOURCE_LABELS.fetch(source.source_type)} from #{source.payer_name}" }
      end
      if @client.has_prior_year_return && by_group.fetch("prior_return", []).empty?
        missing << "Prior-year return (the client said they have one)"
      end
      missing
    end

    MATCH_TIERS = %i[typed_payer typed untyped_payer any].freeze

    def match_tier?(tier, source, document)
      wanted = SOURCE_1099_TYPES[source.source_type]
      type = wanted && PreparerPacketOrder.form_1099_type(document)
      case tier
      when :typed_payer then !wanted.nil? && type == wanted && names_payer?(source, document)
      when :typed then !wanted.nil? && type == wanted
      when :untyped_payer then type.nil? && names_payer?(source, document)
      else fits_source?(source, document)
      end
    end

    def names_payer?(source, document)
      payer = source.payer_name.to_s.downcase
      payer.present? && PreparerPacketOrder.search_text(document).downcase.include?(payer)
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
      pdf.font_size(9) { pdf.text(masked(@firm_name), color: MUTED, style: :bold) }
      pdf.font_size(20) { pdf.text("Preparer packet", style: :bold) }
      pdf.font_size(12) { pdf.text("#{masked(@client.display_name).presence || 'Tax client'} · #{@tax_return.tax_year}") }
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
        [ @tax_return.notice? ? "Agency" : "Filing with", @tax_return.display_agency || JURISDICTION_LABELS.fetch(@tax_return.jurisdiction, "Not set") ],
        [ "Filing status", FILING_STATUS_LABELS.fetch(@client.filing_status.to_s) { @client.filing_status.to_s.humanize.presence || "Not on file" } ],
        [ "Status", status_label ],
        [ "Preparer", @preparer ],
        [ "Reviewer", @reviewer ],
        [ "Taxpayer ID", "Not stored in the app; see the ID documents in this packet" ],
        [ "Email", @client.email.presence || "Not on file" ],
        [ "Phone", @client.phone.presence || "Not on file" ],
        [ "Mailing address", @client.mailing_address.presence || "Not on file" ]
      ].map { |label, value| [ label, masked(value) ] }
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
      pdf.font_size(9) { pdf.text(masked(text), color: missing.empty? ? MUTED : INK) }
      pdf.move_down 10
    end

    def draw_footer(pdf)
      generated = @now.in_time_zone(TIME_ZONE).strftime("%b %-d, %Y %-I:%M %p ChST")
      by = masked(@generated_by&.name).presence || "Tax staff"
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
      masked([ document.filename, document.description ].compact_blank.join(" — "))
    end

    def masked(text)
      self.class.mask_taxpayer_ids(text)
    end

    def uploaded_on(document)
      document.created_at.in_time_zone(TIME_ZONE).strftime("%b %-d, %Y")
    end

    # A business client by its business name (as TaxClient#display_name),
    # a person first name first.
    def client_names
      primary = if @client.business? && @client.business_name.present?
        @client.business_name
      else
        [ @client.first_name, @client.last_name ].compact_blank.join(" ").presence || @client.display_name
      end
      names = [ primary ]
      names << @client.spouse_name if @client.spouse_name.present?
      names.compact_blank.join(" and ").presence || "Not on file"
    end

    def return_label
      type = RETURN_TYPE_LABELS.fetch(@tax_return.return_type, "Return")
      form = @tax_return.display_form_type
      return [ type, form, @tax_return.display_agency ].compact_blank.join(" · ") if @tax_return.notice?

      form.present? && form != "general" ? "#{type} · Form #{form}" : type
    end

    def status_label
      [ @stage_name || "No stage yet", RETURN_FILING_LABELS.fetch(@tax_return.filing_status, nil) ].compact.join(" · ")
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

    def assemble(cover_bytes, cover_pages, documents_pdf, entries)
      combined = CombinePDF.parse(cover_bytes)
      included = entries.select(&:included?)
      combined << documents_pdf unless included.empty?
      bookmarks = [ [ "Cover page", 0 ] ] +
        included.map { |entry| [ "#{entry.group.label}: #{document_label(entry.document)}", entry.first_page - 1 ] }
      raise TooLarge, "The packet came out with an unexpected page count" unless combined.pages.size == cover_pages + included.sum(&:page_count)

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
        { Title: pdf_text_string(title.first(200)), Dest: [ { is_reference_only: true, referenced_object: pages.fetch(index) }, :Fit ] }
      end
      reference = ->(object) { { is_reference_only: true, referenced_object: object } }
      items.each_with_index do |item, index|
        item[:Parent] = reference.call(root)
        item[:Prev] = reference.call(items[index - 1]) if index.positive?
        item[:Next] = reference.call(items[index + 1]) if index < items.size - 1
      end
      root.update(Type: :Outlines, First: reference.call(items.first), Last: reference.call(items.last), Count: items.size)
    end

    # A PDF text string: ASCII as it is, anything else UTF-16BE behind a
    # byte-order mark, so " — " and accented names read right in a viewer's
    # bookmarks instead of as PDFDocEncoding mojibake.
    def pdf_text_string(text)
      return text if text.ascii_only?

      "\uFEFF#{text}".encode(Encoding::UTF_16BE).b
    end
  end
end
