# frozen_string_literal: true

require "nokogiri"
require "roo"
require "tmpdir"
require "uri"
require "zip"

module SafeXlsx
  # Checks an uploaded .xlsx and writes a clean copy for Roo to read, so no
  # reader ever opens the upload itself. The upload's central directory is read
  # once and each part is inflated from exactly its declared bytes, 1 KiB of
  # input at a time, against per-part and archive limits, and must match its
  # declared size and CRC. The copy holds only what Roo needs to show cell
  # values, under fixed names:
  #
  # - xl/workbook.xml and xl/_rels/workbook.xml.rels, written here from the
  #   upload's worksheet list, so Roo never builds a pattern from an uploaded
  #   path and sees exactly the sheets checked here;
  # - xl/worksheets/sheetN.xml for each worksheet the workbook lists;
  # - xl/sharedStrings.xml and xl/styles.xml;
  # - a minimal [Content_Types].xml and _rels/.rels.
  #
  # Everything else (comments, drawings, hyperlinks, external links, media) is
  # inflated, charged to the limits and dropped. Every copied part is XML with
  # no DOCTYPE, and each worksheet's rows and cell coordinates are counted as a
  # stream before Roo builds anything from them. Every entry is checked too,
  # folders included, since the original upload may be stored and downloaded
  # as it is: names, case twins, macros, encryption and where its bytes sit.
  #
  #   SafeXlsx::ValidatedCopy.open_roo(path) { |xlsx, copy| xlsx.sheet(...) }
  #
  # Both helpers clean up the copy, Roo's unpacked files and their temp
  # directory when the block returns or raises.
  class ValidatedCopy
    class Invalid < StandardError
      attr_reader :reason

      def initialize(reason, message)
        @reason = reason
        super(message)
      end
    end

    Sheet = Data.define(:name, :part, :source, :rows, :columns, :formulas)
    # parts: every entry name in the upload, folders included, in archive order.
    # date1904: the workbook counts dates from 1904, as the copy keeps them.
    Copy = Data.define(:path, :sheets, :parts, :date1904) do
      def sheet(name) = sheets.find { |sheet| sheet.name == name }
    end

    # Streams each element with every attribute it carries (local name,
    # prefix, namespace and value, in order), which the XML reader's lookups
    # don't give: they see one unprefixed value per name, while Roo drops
    # prefixes. Errors raise, so a malformed part stops at the first one.
    class ElementStream < Nokogiri::XML::SAX::Document
      def initialize(on_start, on_end)
        super()
        @on_start = on_start
        @on_end = on_end
      end

      def start_element_namespace(name, attributes = [], _prefix = nil, _uri = nil, _namespaces = [])
        @on_start.call(name, attributes)
      end

      def end_element_namespace(_name, _prefix = nil, _uri = nil)
        @on_end&.call
      end

      def error(message)
        raise Nokogiri::XML::SyntaxError, message
      end
    end

    MAX_PARTS = 200
    MAX_PART_BYTES = 20 * 1024 * 1024
    MAX_TOTAL_BYTES = 25 * 1024 * 1024
    # The workbook's own lists are small in every real file.
    MAX_STRUCTURE_PART_BYTES = 5 * 1024 * 1024
    # Excel's own sheet size.
    MAX_ROWS = 1_048_576
    MAX_COLUMNS = 16_384
    COMPRESSED_INPUT_SLICE_BYTES = 1024
    # A folder holds no bytes, but some writers still deflate its empty
    # content (2 bytes; an empty stored block is 5).
    MAX_EMPTY_FOLDER_STREAM_BYTES = 16
    LOCAL_HEADER_SIGNATURE = "PK\x03\x04".b.freeze
    LOCAL_HEADER_BYTES = 30
    XML_PARSE_OPTIONS = Nokogiri::XML::ParseOptions::STRICT | Nokogiri::XML::ParseOptions::NONET

    CONTENT_TYPES_PART = "[Content_Types].xml"
    WORKBOOK_PART = "xl/workbook.xml"
    WORKBOOK_RELS_PART = "xl/_rels/workbook.xml.rels"
    SHARED_STRINGS_PART = "xl/sharedStrings.xml"
    STRUCTURE_PARTS = [ CONTENT_TYPES_PART.downcase, WORKBOOK_PART, WORKBOOK_RELS_PART ].freeze
    STYLES_PART = "xl/styles.xml"
    # Macro and ActiveX parts are refused whatever the file is called.
    MACRO_PART_PATTERN = %r{(?:\A|/)(?:vbaProject|vbaProjectSignature|vbaProjectSignatureAgile|vbaData)\.(?:bin|xml)\z|\Axl/(?:macrosheets|activeX)/}i
    MACRO_CONTENT_TYPE_PATTERN = /vbaProject|macroEnabled|macrosheet|ms-office\.activeX/i
    MACRO_RELATIONSHIP_PATTERN = %r{vbaProject|xlMacrosheet|xlIntlMacrosheet|activeX|/relationships/control\s*\z}i
    # A relationship target, resolved to a package path, in a macro or
    # ActiveX folder or naming a VBA project.
    MACRO_TARGET_PATTERN = %r{(?:\A|/)(?:macrosheets|activeX|vba)(?:/|Project)}i
    # An entry name that is absolute, climbs out with "..", or uses a
    # backslash or drive letter, folders included. RubyZip already reads a
    # backslash as "/", so such names arrive as the forms above.
    UNSAFE_NAME_PATTERN = %r{\A/|\\|\A[A-Za-z]:|(?:\A|/)\.\.(?:/|\z)}
    # Attributes a check reads, which must each appear once and unprefixed:
    # Roo drops prefixes, so a second spelling could say something else.
    CHECKED_ATTRIBUTES = {
      "row" => %w[r], "c" => %w[r],
      "Default" => %w[ContentType Extension PartName], "Override" => %w[ContentType Extension PartName],
      "Relationship" => %w[Id Type Target TargetMode]
    }.freeze
    # A workbook relationship target this class will follow: a plain relative
    # or /xl/ path to an .xml part, never "..", a scheme or an escape.
    TARGET_PATTERN = %r{\A(?:/?xl/)?(?:[A-Za-z0-9._-]+/)*[A-Za-z0-9._-]+\.xml\z}
    RELATIONSHIP_TYPES = {
      worksheet: %w[
        http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet
        http://purl.oclc.org/ooxml/officeDocument/relationships/worksheet
      ],
      shared_strings: %w[
        http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings
        http://purl.oclc.org/ooxml/officeDocument/relationships/sharedStrings
      ],
      styles: %w[
        http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles
        http://purl.oclc.org/ooxml/officeDocument/relationships/styles
      ]
    }.freeze
    MAX_ECHOED_TEXT = 40

    # Yields a Copy whose path is the clean workbook, then deletes it.
    # Options beyond the limits:
    # - row_limit_sheets names the sheets max_rows applies to (all when nil);
    #   every other sheet is held to Excel's own grid, so a sheet the caller
    #   never reads can't refuse the workbook;
    # - rewrite_worksheet receives each worksheet that has formulas as XML
    #   and returns the XML to copy instead (the upload parser drops formula
    #   caches Roo can't convert);
    # - macro_part_pattern widens which part names count as macros;
    # - on_chunk(part_name, bytes) sees every part's inflated bytes, copied or
    #   not, as they are charged to the limits. A part's bytes are only known
    #   to match its size and CRC once open returns or yields.
    def self.open(path, **options, &block)
      Dir.mktmpdir("safe-xlsx") { |dir| block.call(new(path, dir, **options).write) }
    end

    # Yields Roo opened on the clean copy (hyperlinks off, unpacking into a
    # directory this class owns) and the Copy, then closes Roo.
    def self.open_roo(path, **options)
      Dir.mktmpdir("safe-xlsx") do |dir|
        copy = new(path, dir, **options).write
        xlsx = nil
        begin
          xlsx = Roo::Excelx.new(copy.path, no_hyperlinks: true, tmpdir_root: dir)
          yield xlsx, copy
        ensure
          xlsx&.close
        end
      end
    end

    def initialize(path, dir, max_parts: MAX_PARTS, max_part_bytes: MAX_PART_BYTES, max_total_bytes: MAX_TOTAL_BYTES,
                   max_rows: MAX_ROWS, max_columns: MAX_COLUMNS, row_limit_sheets: nil, rewrite_worksheet: nil,
                   macro_part_pattern: MACRO_PART_PATTERN, on_chunk: nil)
      @path = path.to_s
      @dir = dir
      @max_parts = max_parts
      @max_part_bytes = max_part_bytes
      @max_total_bytes = max_total_bytes
      @max_rows = max_rows
      @max_columns = max_columns
      @row_limit_sheets = row_limit_sheets
      @rewrite_worksheet = rewrite_worksheet
      @macro_part_pattern = macro_part_pattern
      @on_chunk = on_chunk
      @used = 0
      # Bytes the copy holds for the parts it keeps, rewritten or not. The
      # input budget above never credits a rewrite that shrank a part.
      @written = 0
    end

    def write
      count = Zip::File.count_entries(@path)
      invalid!(:too_many_parts, "Workbook has #{count} parts, which exceeds the maximum supported #{@max_parts}.") if count > @max_parts

      copy_path = File.join(@dir, "validated.xlsx")
      sheets = entries = nil
      Zip::File.open(@path) do |zip|
        # Parts that share a name collapse into one entry when RubyZip reads them.
        damaged! unless zip.size == count

        entries = zip.entries
        check_entries!(entries)
        parts = entries.reject(&:directory?)
        by_name = parts.index_by { |part| part.name.downcase }
        too_large! if parts.sum { |part| part.size.to_i } > @max_total_bytes

        File.open(@path, "rb") do |io|
          @io = io
          @data_starts = locate_part_data!(entries)
          check_folder_streams!(entries)
          sheets = copy_parts(parts, by_name, copy_path)
        end
      end
      Copy.new(path: copy_path, sheets: sheets, parts: entries.map(&:name), date1904: @date1904 == true)
    rescue Zip::Error
      damaged!
    end

    private

    # Every entry, folders too. Package part names are case-insensitive, and a
    # folder holds no bytes: one that declares any could carry a payload no
    # limit or check here ever reads. A short DEFLATE stream is allowed and
    # must inflate to nothing (check_folder_streams!).
    def check_entries!(entries)
      damaged! unless entries.map { |entry| entry.name.downcase }.uniq.size == entries.size
      damaged! if entries.any? { |entry| entry.name.match?(UNSAFE_NAME_PATTERN) }
      macros! if entries.any? { |entry| entry.name.match?(MACRO_PART_PATTERN) || entry.name.match?(@macro_part_pattern) }
      encrypted! if entries.any?(&:encrypted?)
      damaged! if entries.any? { |entry| entry.directory? && (entry.size.to_i.nonzero? || entry.compressed_size.to_i > MAX_EMPTY_FOLDER_STREAM_BYTES) }
    end

    # A folder's bytes must be a DEFLATE stream that ends exactly at its
    # declared length and inflates to nothing. RubyZip reports every folder
    # as STORED, so the stream is inflated whatever method the folder names.
    def check_folder_streams!(entries)
      entries.each do |entry|
        next unless entry.directory? && entry.compressed_size.to_i.nonzero?

        begin
          read_part!(entry, max_bytes: 0, method: Zip::Entry::DEFLATED) { |_chunk| }
        rescue Invalid
          damaged!
        end
      end
    end

    # The [Content_Types].xml check and the workbook's lists come first, so a
    # declared macro is refused and the parts to keep are known before
    # anything else is read. Every other part is then read in archive order:
    # the ones the workbook uses are checked and copied, the rest only charged.
    def copy_parts(parts, by_name, copy_path)
      types = by_name[CONTENT_TYPES_PART.downcase]
      check_content_types!(read_structure(types), by_name.keys) if types

      workbook = by_name[WORKBOOK_PART] or damaged!
      # A workbook without relationships can only list sheets that fail to resolve.
      rels = by_name[WORKBOOK_RELS_PART]
      listed = listed_sheets(read_structure(workbook), relationships(rels ? read_structure(rels) : nil))
      kept = keep_list(listed, rels, by_name)

      sheets = []
      Zip::OutputStream.open(copy_path) do |out|
        put(out, CONTENT_TYPES_PART, content_types_xml(listed.size, kept))
        put(out, "_rels/.rels", ROOT_RELS_XML)
        put(out, WORKBOOK_PART, workbook_xml(listed))
        put(out, WORKBOOK_RELS_PART, workbook_rels_xml(listed.size, kept))
        (parts - [ types, workbook, rels ]).each do |part|
          role = kept[part.name.downcase]
          next check_relationships_part!(part) if !role && part.name.downcase.end_with?(".rels")
          next read_part!(part) { |_chunk| } unless role

          sheets << copy_kept_part(out, part, role)
        end
      end
      sheets.compact.sort_by { |sheet| sheet.part[/\d+/].to_i }
    end

    # The parts the copy keeps, by upload name: { name => [kind, copy name, sheet] }.
    def keep_list(listed, rels, by_name)
      kept = {}
      keep = lambda do |part_name, role|
        damaged! if kept.key?(part_name) || STRUCTURE_PARTS.include?(part_name)
        kept[part_name] = role
      end
      listed.each_with_index do |sheet, index|
        keep.call(resolve_target!(sheet[:target], by_name), [ :worksheet, "xl/worksheets/sheet#{index + 1}.xml", sheet[:name] ])
      end
      { shared_strings: SHARED_STRINGS_PART, styles: STYLES_PART }.each do |kind, canonical|
        target = @relationships.values.find { |rel| RELATIONSHIP_TYPES.fetch(kind).include?(rel[:type]) }&.dig(:target)
        name = target ? resolve_target!(target, by_name) : (canonical.downcase if by_name.key?(canonical.downcase))
        keep.call(name, [ kind, canonical, nil ]) if name
      end
      kept
    end

    def copy_kept_part(out, part, role)
      kind, copy_name, sheet_name = role
      file = Pathname(@dir).join("part.xml")
      File.open(file, "wb") { |io| read_part!(part) { |chunk| io.write(chunk) } }
      stats = scan!(part.name, file, worksheet: kind == :worksheet, sheet_name: sheet_name)
      if kind == :worksheet && stats[:formulas] && @rewrite_worksheet
        rewritten = @rewrite_worksheet.call(File.binread(file))
        # The limits, checks and counts apply to the XML the copy holds.
        too_large!(part) if rewritten.bytesize > @max_part_bytes
        File.binwrite(file, rewritten)
        stats = scan!(part.name, file, worksheet: true, sheet_name: sheet_name)
      end
      @written += File.size(file)
      too_large! if @written > @max_total_bytes
      out.put_next_entry(Zip::Entry.new("", copy_name, size: File.size(file)))
      File.open(file, "rb") { |io| IO.copy_stream(io, out) }
      return unless kind == :worksheet

      Sheet.new(name: sheet_name, part: copy_name, source: part.name, rows: stats[:rows], columns: stats[:columns], formulas: stats[:formulas])
    ensure
      file&.delete if file&.exist?
    end

    # Any relationships part may point at a macro; the part itself is dropped.
    def check_relationships_part!(part)
      file = Pathname(@dir).join("part.rels")
      File.open(file, "wb") { |io| read_part!(part) { |chunk| io.write(chunk) } }
      check_relationships!(part.name, file)
    ensure
      file&.delete if file&.exist?
    end

    # A known size keeps RubyZip from reserving ZIP64 sizes in the local header.
    def put(out, name, xml)
      out.put_next_entry(Zip::Entry.new("", name, size: xml.bytesize))
      out.write(xml)
    end

    # The cap is charged as the part inflates, so a part that understates its
    # size stops at the cap instead of being buffered whole.
    # A list past its own cap is :structure_too_large, not the archive's
    # :too_large, so callers can say which limit it met.
    def read_structure(part)
      xml = +"".b
      cap = [ MAX_STRUCTURE_PART_BYTES, @max_part_bytes ].min
      read_part!(part, max_bytes: cap, oversize: cap < @max_part_bytes ? :structure_too_large : :too_large) { |chunk| xml << chunk }
      scan!(part.name, xml)
      xml
    end

    # Content types are read from decoded attribute values, so an escaped
    # character or a UTF-16 file can't hide a macro type. A Default only
    # types parts with its extension, so a macro type on an extension no part
    # has (SheetJS declares one for "bin" in every workbook) types nothing.
    def check_content_types!(xml, part_names)
      # Text after the last dot, so "_rels/.rels" has the extension "rels".
      extensions = part_names.filter_map { |name| name.split("/").last.to_s[/\.([^.]*)\z/, 1]&.downcase }.to_set
      each_element(CONTENT_TYPES_PART, xml) do |element, attributes, values|
        if element == "Default"
          extension = values["Extension"].to_s.delete_prefix(".").downcase
          macros! if values["ContentType"].to_s.match?(MACRO_CONTENT_TYPE_PATTERN) && extensions.include?(extension)
          attributes = attributes.reject { |attribute| attribute.localname.in?(%w[Extension ContentType]) }
        end
        macros! if attributes.any? { |attribute| attribute.value.match?(MACRO_CONTENT_TYPE_PATTERN) || attribute.value.delete_prefix("/").match?(MACRO_PART_PATTERN) }
      end
    end

    # A relationship to a macro, macro sheet or ActiveX part, in any
    # relationships part (the original upload may be stored and downloaded).
    def check_relationships!(name, source)
      # Targets are relative to the folder of the part the relationships are for.
      folder = name.split("/")[0...-1]
      folder.pop if folder.last&.casecmp?("_rels")
      each_element(name, source) do |element, _attributes, values|
        next unless element == "Relationship"

        # An external target is a URL, not a package part, so only its type counts.
        external = values["TargetMode"].to_s.casecmp?("External")
        macros! if values["Type"].to_s.match?(MACRO_RELATIONSHIP_PATTERN) || (!external && macro_target?(values["Target"].to_s, folder))
      end
    end

    # The target as a package path: percent escapes decoded, a leading "/"
    # from the package root, anything else from the folder, ".." resolved.
    def macro_target?(target, folder)
      path = URI.decode_uri_component(target).scrub.tr("\\", "/")
      segments = path.start_with?("/") ? [] : folder.dup
      path.split("/").each do |segment|
        next if segment.empty? || segment == "."

        segment == ".." ? segments.pop : segments.push(segment)
      end
      resolved = segments.join("/")
      resolved.match?(MACRO_TARGET_PATTERN) || resolved.match?(MACRO_PART_PATTERN)
    end

    def relationships(xml)
      return @relationships = {} unless xml

      check_relationships!(WORKBOOK_RELS_PART, xml)
      doc = dom(WORKBOOK_RELS_PART, xml)
      @relationships = doc.xpath("/Relationships/Relationship").each_with_object({}) do |node, rels|
        id = node["Id"].to_s
        damaged! if id.empty? || rels.key?(id)
        rels[id] = { type: node["Type"].to_s, target: node["Target"].to_s, external: node["TargetMode"].to_s.casecmp?("External") }
      end
    end

    # The workbook's worksheets in order, as Roo would list them: a sheet
    # whose relationship is another kind (a chart sheet) is left out of the
    # copy, so Roo can't show one sheet's cells under another's name.
    def listed_sheets(xml, rels)
      doc = dom(WORKBOOK_PART, xml)
      @date1904 = doc.xpath("//workbookPr[@date1904]").any? { |node| node["date1904"].match?(/true|1/i) }
      seen = {}
      doc.xpath("/workbook/sheets/sheet").filter_map do |node|
        name = node["name"].to_s
        folded = name.strip.downcase(:fold)
        invalid!(:duplicate_sheet_names, "Workbook has more than one sheet named #{echo(name.strip)}.") if seen.key?(folded)
        seen[folded] = true
        ids = node.attribute_nodes.select { |attribute| attribute.name == "id" }
        damaged! unless ids.one?
        rel = rels[ids.first.value] or damaged!
        next unless RELATIONSHIP_TYPES[:worksheet].include?(rel[:type])

        damaged! if rel[:external]
        { name: name, state: node["state"].presence, target: rel[:target] }
      end
    end

    # The one upload part a relationship target names. Targets are relative
    # to xl/ unless they start with "/"; Roo matched "xl/..." as a suffix, so
    # that spelling is also tried, but only one part may answer.
    def resolve_target!(target, by_name)
      damaged! unless target.match?(TARGET_PATTERN) && !target.split("/").include?("..")
      candidates = target.start_with?("/") ? [ target.delete_prefix("/") ] : [ "xl/#{target}" ]
      candidates << target if target.start_with?("xl/")
      found = candidates.map(&:downcase).uniq.select { |name| by_name.key?(name) }
      damaged! unless found.one?

      found.first
    end

    def dom(name, xml)
      Nokogiri::XML(xml, nil, nil, XML_PARSE_OPTIONS).remove_namespaces!
    rescue Nokogiri::XML::SyntaxError
      invalid_xml!(name)
    end

    # Streams the part once: well-formed, no DOCTYPE (so no entity
    # definitions), and for a worksheet the furthest row and column any cell
    # reaches, counted the way Roo places cells, plus whether it has formulas.
    # Every row and every cell with a reference is bounded wherever it sits,
    # since Roo's streaming reader takes a row at any depth; a cell without
    # one is placed only as a direct child of a row.
    def scan!(name, source, worksheet: false, sheet_name: nil)
      max_rows = (@row_limit_sheets.nil? || @row_limit_sheets.include?(sheet_name)) ? @max_rows : MAX_ROWS
      stats = { rows: 0, columns: 0, formulas: false, max_rows: max_rows }
      count = index = 0
      # One entry per open element: a row's { row:, cells: }, or nil.
      open = []
      on_end = -> { open.pop } if worksheet
      each_element(name, source, on_end: on_end) do |element, _attributes, values|
        next unless worksheet

        row = nil
        case element
        when "row"
          count += 1
          explicit = values["r"].to_s.strip
          index = explicit.match?(/\A\d+\z/) ? explicit.to_i : index + 1
          row = { row: count, cells: 0 }
          reach!(stats, sheet_name, [ count, index ].max, 0)
        when "c"
          parent = open.last
          parent[:cells] += 1 if parent
          ref = values["r"]
          if ref
            reach!(stats, sheet_name, *cell_coordinate(ref))
          elsif parent
            reach!(stats, sheet_name, parent[:row], parent[:cells])
          end
        when "f"
          stats[:formulas] = true
        end
        open.push(row)
      end
      stats
    end

    # source is the XML itself, or a Pathname to stream it from. Yields each
    # element's local name, its attributes and the values of the ones in
    # CHECKED_ATTRIBUTES, and calls on_end at each end tag (an empty element
    # has one too). An element whose checked attribute is prefixed or
    # repeated is damaged.
    def each_element(name, source, on_end: nil)
      checked = lambda do |element, attributes|
        names = CHECKED_ATTRIBUTES.fetch(element, [])
        values = {}
        attributes.each do |attribute|
          next unless names.include?(attribute.localname)
          damaged! if attribute.prefix || values.key?(attribute.localname)

          values[attribute.localname] = attribute.value
        end
        yield element, attributes, values
      end
      parser = Nokogiri::XML::SAX::Parser.new(ElementStream.new(checked, on_end))
      run = lambda do |input|
        refuse_doctype!(name, input)
        input.rewind if input.respond_to?(:rewind)
        input.is_a?(String) ? parser.parse_memory(input) : parser.parse_io(input)
      end
      source.is_a?(Pathname) ? source.open("rb") { |io| run.call(io) } : run.call(source)
    rescue Nokogiri::XML::SyntaxError
      invalid_xml!(name)
    end

    # The SAX parser has no DOCTYPE callback and takes no NONET option, so
    # the prolog is read first, up to the root element, by a reader that
    # does: a part with a DOCTYPE (and so any entity definitions) is refused
    # before SAX reads a byte.
    def refuse_doctype!(name, input)
      Nokogiri::XML::Reader(input, nil, nil, XML_PARSE_OPTIONS).each do |node|
        invalid_xml!(name) if node.node_type == Nokogiri::XML::Reader::TYPE_DOCUMENT_TYPE
        break if node.node_type == Nokogiri::XML::Reader::TYPE_ELEMENT
      end
    end

    # Roo's own reading of a cell reference ("AB12"), so the bounds checked
    # here are the ones it will use.
    def cell_coordinate(ref)
      coordinate = Roo::Utils.extract_coordinate(ref)
      [ coordinate.row, coordinate.column ]
    rescue ArgumentError
      damaged!
    end

    def reach!(stats, sheet_name, row, column)
      stats[:rows] = row if row > stats[:rows]
      stats[:columns] = column if column > stats[:columns]
      if stats[:rows] > stats[:max_rows]
        invalid!(:too_many_rows, "Workbook sheet #{echo(sheet_name)} exceeds the maximum supported #{stats[:max_rows]} rows.")
      end
      return unless stats[:columns] > @max_columns

      invalid!(:too_many_columns, "Workbook sheet #{echo(sheet_name)} exceeds the maximum supported #{@max_columns} columns.")
    end

    # Where each entry's bytes start, after its local header's name and extra
    # field. Nothing else in the local header is used. An entry whose
    # declared bytes run into the next entry's header is refused; folders are
    # placed too, so none can share or overlap a part's bytes.
    def locate_part_data!(entries)
      spans = entries.map do |part|
        offset = part.local_header_offset.to_i
        @io.seek(offset)
        header = @io.read(LOCAL_HEADER_BYTES).to_s.b
        damaged! unless header.bytesize == LOCAL_HEADER_BYTES && header.start_with?(LOCAL_HEADER_SIGNATURE)

        name_length, extra_length = header.unpack("@26vv")
        start = offset + LOCAL_HEADER_BYTES + name_length + extra_length
        [ part.name, offset, start, start + part.compressed_size.to_i ]
      end
      spans.sort_by { |span| span[1] }.each_cons(2) do |(_, _, _, finish), (_, next_offset)|
        damaged! if finish > next_offset
      end
      spans.to_h { |name, _, start| [ name, start ] }
    end

    # Inflates one part from exactly its declared compressed bytes, a 1 KiB
    # slice at a time, and charges every inflated chunk against the per-part
    # and archive limits before passing it on. RubyZip's own reader inflates
    # 32 KiB of input per step, which a crafted part can expand to ~32 MiB
    # before control returns; a 1 KiB slice bounds that to about 1 MiB.
    # A DEFLATE stream must end exactly at the declared length, a STORED
    # part's two sizes must agree, and the bytes must match the central
    # directory's size and CRC.
    def read_part!(part, max_bytes: @max_part_bytes, oversize: :too_large, method: part.compression_method, &block)
      too_large!(part, oversize) if part.size.to_i > max_bytes
      encrypted! if part.encrypted?

      inflater = case method
      when Zip::Entry::DEFLATED then Zlib::Inflate.new(-Zlib::MAX_WBITS)
      when Zip::Entry::STORED
        damaged! unless part.compressed_size.to_i == part.size.to_i

        nil
      else invalid!(:unsupported_compression, "Workbook uses an unsupported compression method.")
      end

      size = 0
      crc = Zlib.crc32
      charge = lambda do |chunk|
        size += chunk.bytesize
        too_large!(part, oversize) if size > max_bytes
        @used += chunk.bytesize
        too_large! if @used > @max_total_bytes

        crc = Zlib.crc32(chunk, crc)
        @on_chunk&.call(part.name, chunk)
        block.call(chunk)
      end

      @io.seek(@data_starts.fetch(part.name))
      expected = part.compressed_size.to_i
      consumed = 0
      while consumed < expected
        slice = @io.read([ expected - consumed, COMPRESSED_INPUT_SLICE_BYTES ].min)
        damaged! if slice.nil? || slice.empty?

        consumed += slice.bytesize
        inflater ? inflater.inflate(slice) { |chunk| charge.call(chunk) } : charge.call(slice)
        damaged! if inflater&.finished? && consumed < expected
      end
      damaged! if inflater && !(inflater.finished? && inflater.total_in == expected)
      damaged! unless size == part.size.to_i && crc == part.crc.to_i
    rescue Zlib::Error
      damaged!
    ensure
      inflater&.close
    end

    ROOT_RELS_XML = <<~XML.delete("\n")
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
      </Relationships>
    XML
    SPREADSHEETML = "application/vnd.openxmlformats-officedocument.spreadsheetml"
    MAIN_NAMESPACE = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    RELATIONSHIP_NAMESPACE = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

    def content_types_xml(sheet_count, kept)
      build do |xml|
        xml.Types(xmlns: "http://schemas.openxmlformats.org/package/2006/content-types") do
          xml.Default(Extension: "rels", ContentType: "application/vnd.openxmlformats-package.relationships+xml")
          xml.Default(Extension: "xml", ContentType: "application/xml")
          xml.Override(PartName: "/#{WORKBOOK_PART}", ContentType: "#{SPREADSHEETML}.sheet.main+xml")
          (1..sheet_count).each { |n| xml.Override(PartName: "/xl/worksheets/sheet#{n}.xml", ContentType: "#{SPREADSHEETML}.worksheet+xml") }
          xml.Override(PartName: "/#{SHARED_STRINGS_PART}", ContentType: "#{SPREADSHEETML}.sharedStrings+xml") if kept?(kept, :shared_strings)
          xml.Override(PartName: "/#{STYLES_PART}", ContentType: "#{SPREADSHEETML}.styles+xml") if kept?(kept, :styles)
        end
      end
    end

    def workbook_xml(listed)
      build do |xml|
        xml.workbook(xmlns: MAIN_NAMESPACE, "xmlns:r" => RELATIONSHIP_NAMESPACE) do
          xml.workbookPr(date1904: "1") if @date1904
          xml.sheets do
            listed.each_with_index do |sheet, index|
              attributes = { name: sheet[:name], sheetId: index + 1, "r:id" => "rId#{index + 1}" }
              attributes[:state] = sheet[:state] if sheet[:state]
              xml.sheet(attributes)
            end
          end
        end
      end
    end

    def workbook_rels_xml(sheet_count, kept)
      types = RELATIONSHIP_TYPES.transform_values(&:first)
      build do |xml|
        xml.Relationships(xmlns: "http://schemas.openxmlformats.org/package/2006/relationships") do
          (1..sheet_count).each { |n| xml.Relationship(Id: "rId#{n}", Type: types[:worksheet], Target: "worksheets/sheet#{n}.xml") }
          xml.Relationship(Id: "rId#{sheet_count + 1}", Type: types[:shared_strings], Target: "sharedStrings.xml") if kept?(kept, :shared_strings)
          xml.Relationship(Id: "rId#{sheet_count + 2}", Type: types[:styles], Target: "styles.xml") if kept?(kept, :styles)
        end
      end
    end

    def kept?(kept, kind)
      kept.each_value.any? { |(role)| role == kind }
    end

    def build(&block)
      Nokogiri::XML::Builder.new(encoding: "UTF-8", &block).to_xml.b
    end

    def echo(text)
      text = text.to_s
      text.length > MAX_ECHOED_TEXT ? "#{text[0, MAX_ECHOED_TEXT]}…" : text
    end

    def invalid!(reason, message)
      raise Invalid.new(reason, message)
    end

    def damaged!
      invalid!(:damaged, "Workbook file is damaged.")
    end

    def encrypted!
      invalid!(:encrypted, "Encrypted workbooks are not supported.")
    end

    def macros!
      invalid!(:macros, "Workbook contains macros.")
    end

    def invalid_xml!(name)
      invalid!(:invalid_xml, "Workbook part #{echo(name)} is not valid XML.")
    end

    def too_large!(part = nil, reason = :too_large)
      return invalid!(:too_large, "Workbook exceeds the maximum supported uncompressed size.") unless part

      invalid!(reason, "Workbook entry #{echo(part.name)} exceeds the maximum supported uncompressed size.")
    end
  end
end
