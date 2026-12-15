# frozen_string_literal: true

require "csv"
require "zip"
require "ole/storage"
require "timeout"
require "tmpdir"

# Identifies content without a filename or browser MIME hint. OOXML is inspected
# before any converter sees it, including every entry's actual expanded bytes.
class ClientDocumentFileValidator
  MAX_ZIP_ENTRIES = 1_000
  MAX_EXPANDED_BYTES = 100.megabytes
  MAX_EMBEDDING_DEPTH = 3
  MAX_ZIP_PADDING = 4.kilobytes
  PROGRAM_EXTENSIONS = %w[exe dll com scr msi msp bat cmd ps1 psm1 sh bash zsh fish py pyc pyo rb pl php js mjs cjs vbs vbe wsf wsh hta jar class app dmg deb rpm].freeze
  PROGRAM_SIGNATURES = [ "MZ", "\x7FELF", "#!", "\xFE\xED\xFA\xCE", "\xCE\xFA\xED\xFE",
    "\xFE\xED\xFA\xCF", "\xCF\xFA\xED\xFE", "\xCA\xFE\xBA\xBE", "\xBE\xBA\xFE\xCA",
    "\xCA\xFE\xBA\xBF", "\xBF\xBA\xFE\xCA" ].map(&:b).freeze
  HYPERLINK_RELATIONSHIPS = %w[
    http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink
    http://purl.oclc.org/ooxml/officeDocument/relationships/hyperlink
  ].freeze
  TYPES = {
    "pdf" => "application/pdf", "png" => "image/png", "jpg" => "image/jpeg", "jpeg" => "image/jpeg",
    "webp" => "image/webp", "txt" => "text/plain", "csv" => "text/csv",
    "doc" => "application/msword", "xls" => "application/vnd.ms-excel",
    "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  }.freeze
  MACRO_PART_NAMES = /vba|macro|activex|encryptedpackage/i
  MACROS_OR_PROGRAMS = "contains macros or embedded programs. Please export a macro-free file or PDF."
  CAPTURED_PARTS = [ "[Content_Types].xml", "word/document.xml", "xl/workbook.xml", "ppt/presentation.xml" ].freeze
  SECTION_TOO_LARGE = "contains an Office section that is too large to preview. Please export a smaller file."
  WORKBOOK_REFUSALS = {
    too_many_parts: "contains too many items. Please export a smaller Office file.",
    too_large: "expands to more than 100 MB. Please export a smaller Office file.",
    structure_too_large: SECTION_TOO_LARGE,
    macros: MACROS_OR_PROGRAMS
  }.freeze
  DEFAULT_MAX_MB = 25
  UNREADABLE = "could not be read as a supported file. Please export it again as PDF, XLSX, CSV or TXT."
  class InvalidFile < StandardError; end

  attr_reader :content_type

  # max_bytes: Tax Documents Vault uploads (#973) allow 50 MB; every other
  # caller keeps ClientDocument's 25 MB. max_mb is the limit people are told;
  # it stays the documented size even when specs shrink max_bytes.
  def initialize(file, max_bytes: ClientDocument::MAX_FILE_SIZE, max_mb: nil)
    @file = file
    @max_bytes = max_bytes
    @max_mb = max_mb || (max_bytes == ClientDocument::MAX_FILE_SIZE ? DEFAULT_MAX_MB : max_bytes / 1.megabyte)
    @extension = File.extname(file.original_filename.to_s).delete(".").downcase
  end

  def validate!
    raise InvalidFile, "must not be empty" if @file.size.to_i <= 0
    raise InvalidFile, too_large_message if @file.size.to_i > @max_bytes
    unless TYPES.key?(@extension)
      raise InvalidFile, "must be one of: #{TYPES.keys.join(', ')}. Macro-enabled files and programs are not supported."
    end

    @file.tempfile.rewind
    bytes = @file.tempfile.read(@max_bytes + 1)
    raise InvalidFile, too_large_message if bytes.bytesize > @max_bytes
    raise InvalidFile, "could not be read completely. Please choose the file again." unless bytes.bytesize == @file.size.to_i

    detected = Marcel::MimeType.for(StringIO.new(bytes))
    @content_type = TYPES.fetch(@extension)
    case @extension
    when "docx", "xlsx" then validate_office_zip!(bytes)
    when "doc", "xls" then validate_legacy_office!(bytes)
    when "txt", "csv" then validate_text!(bytes, detected)
    else
      mismatch! unless detected == @content_type
    end
    validate_declared_type!
    @content_type
  rescue InvalidFile
    raise
  rescue StandardError
    raise InvalidFile, UNREADABLE
  ensure
    @file.tempfile.rewind
  end

  private

  def too_large_message
    "must be #{@max_mb} MB or smaller"
  end

  def mismatch!
    raise InvalidFile, "does not match its file extension. Please export it again in the correct format."
  end

  def validate_declared_type!
    declared = @file.content_type.to_s.split(";").first.to_s.strip.downcase
    # Browsers commonly send these ambiguous MIME values for CSV/TXT/Office.
    # They never decide the stored type: the byte/container checks above do.
    compatible = [ @content_type, "", "application/octet-stream" ]
    compatible += [ "text/plain", "application/vnd.ms-excel", "application/csv", "text/x-csv" ] if @extension == "csv"
    mismatch! unless compatible.include?(declared)
  end

  def validate_text!(bytes, detected)
    text = decode_text(bytes)
    mismatch! if text.match?(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]/)
    mismatch! unless [ "text/plain", "text/csv", "application/octet-stream" ].include?(detected)
    mismatch! if text.start_with?("#!")
    return unless @extension == "csv"

    CSV.new(text.delete_prefix("\uFEFF"), liberal_parsing: true, field_size_limit: 1.megabyte).each do |row|
      raise InvalidFile, "has too many columns. Please split the CSV into smaller files." if row.size > 1_000
    end
  rescue CSV::MalformedCSVError
    raise InvalidFile, "is not a readable CSV. Please export it again as CSV or XLSX."
  end

  def decode_text(bytes)
    encoding = if bytes.start_with?("\xFF\xFE".b)
      Encoding::UTF_16LE
    elsif bytes.start_with?("\xFE\xFF".b)
      Encoding::UTF_16BE
    elsif bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      Encoding::UTF_8
    else
      Encoding::Windows_1252
    end
    bytes.dup.force_encoding(encoding).encode(Encoding::UTF_8).delete_prefix("\uFEFF")
  rescue EncodingError
    mismatch!
  end

  def validate_office_zip!(bytes, extension: @extension, depth: 0, budget: { entries: 0, expanded: 0 })
    raise InvalidFile, "contains too many nested Office files. Please export as PDF." if depth > MAX_EMBEDDING_DEPTH
    mismatch! unless bytes.start_with?("PK\x03\x04".b)
    bytes = validate_zip_directory!(bytes)
    parts = {}
    metadata = {}
    inspect = ->(name, chunk) { inspect_chunk!(parts, name, chunk, budget) }
    # Each read part is checked, and an embedded package dropped, as soon as
    # its bytes are known to be the part's own.
    finish = lambda do |name|
      data = parts.dig(name, :data) || "".b
      validate_relationships!(data) if name.downcase.end_with?(".rels")
      if embedded_part?(name)
        validate_office_zip!(data, extension: File.extname(name).delete(".").downcase, depth: depth + 1, budget: budget)
        parts.delete(name)
      end
      metadata[name] = data if captured_part?(name)
    end
    if extension == "xlsx"
      names = read_workbook_parts!(bytes, budget, &inspect)
      names.each(&finish)
    else
      names = read_office_parts!(bytes, budget, finish, &inspect)
    end
    main, root_name, main_type = {
      "docx" => [ "word/document.xml", "document", "wordprocessingml.document" ],
      "xlsx" => [ "xl/workbook.xml", "workbook", "spreadsheetml.sheet" ],
      "pptx" => [ "ppt/presentation.xml", "presentation", "presentationml.presentation" ]
    }.fetch(extension)
    mismatch! unless names.map(&:downcase).include?("_rels/.rels") && metadata.key?(main)
    types = safe_xml(metadata.fetch("[Content_Types].xml", ""))
    overrides = types.xpath("//*[local-name()='Override']")
    # A Default types only the parts with its extension: SheetJS declares a
    # macro type for "bin" in every export without writing a .bin part.
    extensions = names.filter_map { |name| name.split("/").last.to_s[/\.([^.]*)\z/, 1]&.downcase }
    defaults = types.xpath("//*[local-name()='Default']").select { |node| extensions.include?(node["Extension"].to_s.delete_prefix(".").downcase) }
    mismatch! if (overrides.to_a + defaults).any? { |node| node["ContentType"].to_s.match?(/macro|vba|activeX/i) }
    expected = "application/vnd.openxmlformats-officedocument.#{main_type}.main+xml"
    mismatch! unless overrides.any? { |node| node["PartName"] == "/#{main}" && node["ContentType"] == expected }
    root = safe_xml(metadata.fetch(main)).root
    mismatch! unless root&.name == root_name
  end

  # A workbook's parts are read by SafeXlsx, which inflates each one from
  # exactly its central-directory bytes against the shared budget and checks
  # its size and CRC, the entry count, duplicates and overlaps, then confirms
  # the workbook itself is one Roo can read safely. Every entry name, folders
  # included, is checked here too; only files are returned.
  def read_workbook_parts!(bytes, budget, &inspect)
    names = Dir.mktmpdir("client-document-xlsx") do |dir|
      path = File.join(dir, "upload.xlsx")
      File.binwrite(path, bytes)
      expanded = budget[:expanded]
      SafeXlsx::ValidatedCopy.open(path, max_parts: MAX_ZIP_ENTRIES - budget[:entries], max_part_bytes: MAX_EXPANDED_BYTES,
        max_total_bytes: MAX_EXPANDED_BYTES - expanded, macro_part_pattern: MACRO_PART_NAMES, on_chunk: inspect) do |copy|
        budget[:entries] += copy.parts.size
        copy.parts
      end
    end
    names.each { |name| check_part_name!(name) }
    names.reject { |name| name.end_with?("/") }
  rescue SafeXlsx::ValidatedCopy::Invalid => error
    mismatch! if error.reason == :encrypted
    raise InvalidFile, WORKBOOK_REFUSALS.fetch(error.reason, UNREADABLE)
  end

  # Other Office packages are read with RubyZip, entry by entry; finish
  # checks each file before the next one is read.
  def read_office_parts!(bytes, budget, finish, &inspect)
    names = []
    Zip::File.open_buffer(StringIO.new(bytes)) do |zip|
      budget[:entries] += zip.entries.size
      raise InvalidFile, "contains too many items. Please export a smaller Office file." if budget[:entries] > MAX_ZIP_ENTRIES
      zip.each do |entry|
        name = entry.name
        mismatch! if entry.encrypted? || names.any? { |seen| seen.casecmp?(name) }
        check_part_name!(name)
        names << name
        if entry.size > MAX_EXPANDED_BYTES || budget[:expanded] + entry.size > MAX_EXPANDED_BYTES
          raise InvalidFile, "expands to more than 100 MB. Please export a smaller Office file."
        end
        next if entry.directory?

        entry.get_input_stream do |stream|
          while (chunk = stream.read(64.kilobytes)) && !chunk.empty?
            inspect.call(name, chunk)
          end
        end
        finish.call(name)
      end
    end
    names.reject { |name| name.end_with?("/") }
  end

  def check_part_name!(name)
    mismatch! if name.start_with?("/", "\\") || name.split(/[\\\/]/).include?("..")
    raise InvalidFile, MACROS_OR_PROGRAMS if name.match?(MACRO_PART_NAMES)
    return if name.end_with?("/")

    embedded_extension = File.extname(name).delete(".").downcase
    raise InvalidFile, MACROS_OR_PROGRAMS if PROGRAM_EXTENSIONS.include?(embedded_extension) || (embedded_part?(name) && !%w[xlsx docx pptx].include?(embedded_extension))
  end

  # Charges each inflated chunk to the shared budget, refuses a part that
  # starts like a program, and keeps the parts checked after reading.
  def inspect_chunk!(parts, name, chunk, budget)
    budget[:expanded] += chunk.bytesize
    raise InvalidFile, "expands to more than 100 MB. Please export a smaller Office file." if budget[:expanded] > MAX_EXPANDED_BYTES
    part = parts[name] ||= { prefix: +"".b, data: +"".b }
    part[:prefix] << chunk.byteslice(0, 4 - part[:prefix].bytesize) if part[:prefix].bytesize < 4
    if PROGRAM_SIGNATURES.any? { |signature| part[:prefix].start_with?(signature) }
      raise InvalidFile, "contains embedded programs. Please export a macro-free file or PDF."
    end
    captured = captured_part?(name)
    return unless captured || embedded_part?(name)
    raise InvalidFile, SECTION_TOO_LARGE if captured && part[:data].bytesize + chunk.bytesize > 5.megabytes

    part[:data] << chunk
  end

  def captured_part?(name)
    name.downcase.end_with?(".rels") || CAPTURED_PARTS.include?(name)
  end

  def embedded_part?(name)
    name.split(/[\\\/]/).any? { |part| part.casecmp?("embeddings") }
  end

  def validate_relationships!(bytes)
    safe_xml(bytes).xpath("//*[local-name()='Relationship']").each do |relationship|
      next unless relationship["TargetMode"].to_s.casecmp?("External")
      next if HYPERLINK_RELATIONSHIPS.include?(relationship["Type"])
      # Workbook links and templates on the uploader's own disk are common and
      # fetch nothing. Online and network-share targets can be fetched on open.
      next if local_target?(relationship["Target"])

      raise InvalidFile, "contains external resources. Embed images and linked content before uploading, or export as PDF."
    end
  end

  def local_target?(target)
    path = CGI.unescape(target.to_s.strip).tr("\\", "/").sub(/\Afile:/i, "")
    path = path.sub(%r{\A//(localhost)?(?=/)}i, "")
    return false if path.start_with?("//")
    return true if path.match?(%r{\A/?[a-z]:/}i)

    !path.match?(/\A[a-z][a-z0-9+.\-]+:/i)
  end

  def validate_zip_directory!(bytes)
    # Bound entries before rubyzip allocates a central-directory object per
    # entry. ZIP64/spanned archives are unnecessary for a 25 MiB Office file.
    offset = bytes.rindex("PK\x05\x06".b)
    mismatch! unless offset && offset + 22 <= bytes.bytesize
    disk, directory_disk, disk_count, total_count, directory_bytes, directory_offset, comment_bytes = bytes.byteslice(offset + 4, 18).unpack("vvvvVVv")
    if total_count > MAX_ZIP_ENTRIES
      raise InvalidFile, "contains too many items. Please export a smaller Office file."
    end
    mismatch! unless disk.zero? && directory_disk.zero? && disk_count == total_count &&
      directory_offset + directory_bytes == offset
    archive_end = offset + 22 + comment_bytes
    padding = bytes.bytesize - archive_end
    mismatch! unless padding.between?(0, MAX_ZIP_PADDING) && bytes.byteslice(archive_end, padding).match?(/\A[\x00\x09\x0A\x0D\x20]*\z/n)
    bytes.byteslice(0, archive_end)
  end

  def safe_xml(bytes)
    mismatch! if bytes.bytesize > 5.megabytes || bytes.include?("<!DOCTYPE") || bytes.include?("<!ENTITY")
    Nokogiri::XML(bytes) { |config| config.strict.nonet }
  end

  def validate_biff!(bytes)
    mismatch! if bytes.empty?
    offset = 0
    while offset < bytes.bytesize
      mismatch! if offset + 4 > bytes.bytesize
      record, length = bytes.byteslice(offset, 4).unpack("vv")
      mismatch! if offset + 4 + length > bytes.bytesize
      # BIFF BOF substream types: 0x40 Excel 4 macros, 0x06 VB module;
      # FILEPASS denotes encrypted content which cannot be validated here.
      macro = [ 0x0809, 0x0409, 0x0209, 0x0009 ].include?(record) && length >= 4 && [ 0x40, 0x06 ].include?(bytes.byteslice(offset + 6, 2).unpack1("v"))
      if macro || record == 0x002f
        raise InvalidFile, "contains macros or protected content. Please export a macro-free XLSX or PDF."
      end
      if offset.zero?
        mismatch! unless [ 0x0809, 0x0409, 0x0209, 0x0009 ].include?(record) && length >= 4 && bytes.byteslice(6, 2).unpack1("v") == 0x0005
      end
      offset += 4 + length
    end
  end

  def validate_legacy_office!(bytes)
    if @extension == "xls" && !bytes.start_with?([ 0xD0, 0xCF, 0x11, 0xE0 ].pack("C*"))
      text = decode_text(bytes)
      unless text.match?(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]/)
        raise InvalidFile, "This file is a web page or text file named .xls. Please export as .xlsx, .csv or PDF."
      end
    end
    mismatch! unless bytes.start_with?([ 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1 ].pack("C*"))
    Timeout.timeout(5) do
      Ole::Storage.open(StringIO.new(bytes)) do |ole|
        names = ole.dirents.map { |entry| entry.name.to_s }
        if names.any? { |name| name.match?(/vba|macro|_VBA_PROJECT|encryptedpackage|objectpool/i) }
          raise InvalidFile, "contains macros or embedded programs. Please export a macro-free XLSX, DOCX or PDF."
        end
        word = names.include?("WordDocument") && (names & %w[0Table 1Table]).any?
        excel = (names & %w[Workbook Book]).any?
        mismatch! unless @extension == "doc" ? word && !excel : excel && !word
        validate_biff!(ole.file.read((names & %w[Workbook Book]).first)) if excel
        mismatch! if word && !ole.file.read("WordDocument").start_with?("\xEC\xA5".b)
      end
    end
  end
end
