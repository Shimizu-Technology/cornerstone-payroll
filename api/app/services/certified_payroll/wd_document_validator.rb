# frozen_string_literal: true

require "digest"

module CertifiedPayroll
  # The incorporated wage determination PDF (docs/certified-payroll/BUILD_PLAN.md
  # CP-0.4). Like a signed form scan it is checked without a virus scanner: a
  # .pdf extension, the PDF header, the file's real type, a size cap on the bytes
  # actually read, and a cleaned filename. PDF only: a wage determination is
  # published and incorporated as a document, not a photo.
  class WdDocumentValidator
    class InvalidFile < StandardError; end

    MAX_FILE_SIZE = EmployeeSignedFormUpload::MAX_FILE_SIZE
    CONTENT_TYPE = "application/pdf"

    Result = Struct.new(:bytes, :content_type, :byte_size, :sha256, :original_filename, keyword_init: true)

    def initialize(file)
      @file = file
    end

    def validate!
      unless @file.respond_to?(:tempfile) && @file.respond_to?(:original_filename) && @file.respond_to?(:content_type)
        raise InvalidFile, "Choose a PDF from your device and try again."
      end

      raw_filename = @file.original_filename.to_s
      raise InvalidFile, "must be a PDF file." unless File.extname(raw_filename).casecmp?(".pdf")

      declared_size = @file.size.to_i
      raise InvalidFile, "must not be empty." if declared_size <= 0
      raise InvalidFile, "must be 10 MB or smaller." if declared_size > MAX_FILE_SIZE

      io = @file.tempfile || @file
      io.rewind
      bytes = io.read(MAX_FILE_SIZE + 1)
      raise InvalidFile, "must not be empty." if bytes.nil? || bytes.empty?
      raise InvalidFile, "must be 10 MB or smaller." if bytes.bytesize > MAX_FILE_SIZE
      raise InvalidFile, "could not be read completely. Please choose the file again." unless bytes.bytesize == declared_size

      mismatch! unless bytes.start_with?("%PDF-".b) && Marcel::MimeType.for(StringIO.new(bytes)) == CONTENT_TYPE
      declared = @file.content_type.to_s.split(";").first.to_s.strip.downcase
      mismatch! unless [ CONTENT_TYPE, "", "application/octet-stream" ].include?(declared)

      name = EmployeeSignedFormUpload.sanitize_filename(raw_filename)
      name = "wage-determination.pdf" if name.blank?
      Result.new(bytes: bytes, content_type: CONTENT_TYPE, byte_size: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes),
        original_filename: name)
    rescue InvalidFile
      raise
    rescue StandardError
      raise InvalidFile, "could not be read as a PDF file."
    ensure
      io = @file.respond_to?(:tempfile) ? (@file.tempfile || @file) : nil
      io.rewind if io.respond_to?(:rewind)
    end

    private

    def mismatch!
      raise InvalidFile, "isn't a PDF. Save or export it again as a PDF file."
    end
  end
end
