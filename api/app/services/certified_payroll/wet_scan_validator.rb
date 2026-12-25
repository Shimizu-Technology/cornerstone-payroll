# frozen_string_literal: true

require "digest"

module CertifiedPayroll
  # The scan of a WH-347 signed in ink (docs/certified-payroll/BUILD_PLAN.md
  # CP-1.7, SPEC.md §6 item 2), checked like a signed form scan
  # (WdDocumentValidator): an allowed extension, the file's real type read from
  # its bytes, a declared type that agrees, a 10 MB cap on the bytes actually
  # read, and a cleaned filename. PDF, PNG or JPEG.
  class WetScanValidator
    class InvalidFile < StandardError; end

    MAX_FILE_SIZE = EmployeeSignedFormUpload::MAX_FILE_SIZE
    TYPES = {
      "application/pdf" => { extensions: %w[.pdf], magic: [ "%PDF-".b ], extension: "pdf" },
      "image/png" => { extensions: %w[.png], magic: [ "\x89PNG\r\n\x1A\n".b ], extension: "png" },
      "image/jpeg" => { extensions: %w[.jpg .jpeg], magic: [ "\xFF\xD8\xFF".b ], extension: "jpg" }
    }.freeze

    Result = Struct.new(:bytes, :content_type, :extension, :byte_size, :sha256, :original_filename, keyword_init: true)

    def initialize(file)
      @file = file
    end

    def validate!
      unless @file.respond_to?(:tempfile) && @file.respond_to?(:original_filename) && @file.respond_to?(:content_type)
        raise InvalidFile, "is missing. Choose the signed PDF or photo from your device and try again."
      end

      raw_filename = @file.original_filename.to_s
      extension = File.extname(raw_filename).downcase
      content_type, rule = TYPES.find { |_type, entry| entry[:extensions].include?(extension) }
      raise InvalidFile, "must be a PDF, PNG or JPEG file." unless rule

      declared_size = @file.size.to_i
      raise InvalidFile, "must not be empty." if declared_size <= 0
      raise InvalidFile, "must be 10 MB or smaller." if declared_size > MAX_FILE_SIZE

      io = @file.tempfile || @file
      io.rewind
      bytes = io.read(MAX_FILE_SIZE + 1)
      raise InvalidFile, "must not be empty." if bytes.nil? || bytes.empty?
      raise InvalidFile, "must be 10 MB or smaller." if bytes.bytesize > MAX_FILE_SIZE
      raise InvalidFile, "could not be read completely. Please choose the file again." unless bytes.bytesize == declared_size

      mismatch! unless rule[:magic].any? { |magic| bytes.start_with?(magic) } &&
        Marcel::MimeType.for(StringIO.new(bytes)) == content_type
      declared = @file.content_type.to_s.split(";").first.to_s.strip.downcase
      mismatch! unless [ content_type, "", "application/octet-stream" ].include?(declared)

      name = EmployeeSignedFormUpload.sanitize_filename(raw_filename)
      name = "signed-wh347.#{rule[:extension]}" if name.blank?
      Result.new(bytes: bytes, content_type: content_type, extension: rule[:extension], byte_size: bytes.bytesize,
        sha256: Digest::SHA256.hexdigest(bytes), original_filename: name)
    rescue InvalidFile
      raise
    rescue StandardError
      raise InvalidFile, "could not be read. Save it again as a PDF, PNG or JPEG file."
    ensure
      io = @file.respond_to?(:tempfile) ? (@file.tempfile || @file) : nil
      io.rewind if io.respond_to?(:rewind)
    end

    private

    def mismatch!
      raise InvalidFile, "doesn't match its file type. Save or export it again as a PDF, PNG or JPEG file."
    end
  end
end
