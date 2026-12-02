# frozen_string_literal: true

require "digest"
require "stringio"

# Validates signed paper form scans/PDFs (W-4, I-9, W-9) without a virus
# scanner: enforces PDF/PNG/JPEG/WebP only, 10 MB cap on actual read bytes,
# extension + Marcel magic-byte match, declared MIME compatibility, file
# header structure, and filename sanitization.
class SignedFormUploadFileValidator
  class InvalidFile < StandardError; end

  MAX_FILE_SIZE = EmployeeSignedFormUpload::MAX_FILE_SIZE
  TYPES = {
    "pdf" => "application/pdf",
    "png" => "image/png",
    "jpg" => "image/jpeg",
    "jpeg" => "image/jpeg",
    "webp" => "image/webp"
  }.freeze

  Result = Struct.new(:bytes, :content_type, :byte_size, :sha256, :extension, :original_filename, keyword_init: true)

  def initialize(file, form_kind:)
    @file = file
    @form_kind = form_kind.to_s
  end

  def validate!
    unless @file.respond_to?(:tempfile) && @file.respond_to?(:original_filename) && @file.respond_to?(:content_type)
      raise InvalidFile, "Choose a file from your device and try again."
    end

    raw_filename = @file.original_filename.to_s
    extension = File.extname(raw_filename).delete(".").downcase
    unless TYPES.key?(extension)
      raise InvalidFile, "must be a PDF, PNG, JPEG, or WebP file."
    end

    declared_size = @file.size.to_i
    raise InvalidFile, "must not be empty." if declared_size <= 0
    raise InvalidFile, "must be 10 MB or smaller." if declared_size > MAX_FILE_SIZE

    io = @file.tempfile || @file
    io.rewind
    bytes = io.read(MAX_FILE_SIZE + 1)
    raise InvalidFile, "must not be empty." if bytes.nil? || bytes.empty?
    raise InvalidFile, "must be 10 MB or smaller." if bytes.bytesize > MAX_FILE_SIZE
    raise InvalidFile, "could not be read completely. Please choose the file again." unless bytes.bytesize == declared_size

    expected_type = TYPES.fetch(extension)
    detected = Marcel::MimeType.for(StringIO.new(bytes))
    mismatch! unless detected == expected_type

    validate_header!(bytes, expected_type)
    validate_declared_type!(expected_type)

    sanitized_name = EmployeeSignedFormUpload.sanitize_filename(raw_filename)
    if sanitized_name.blank? || (@form_kind == "w9" && W9Digital.full_tin?(sanitized_name))
      sanitized_name = "signed-#{@form_kind}.#{extension}"
    end

    Result.new(
      bytes: bytes,
      content_type: expected_type,
      byte_size: bytes.bytesize,
      sha256: Digest::SHA256.hexdigest(bytes),
      extension: extension == "jpeg" ? "jpg" : extension,
      original_filename: sanitized_name
    )
  rescue InvalidFile
    raise
  rescue StandardError
    raise InvalidFile, "could not be read as a supported PDF, PNG, JPEG, or WebP file."
  ensure
    io = @file.respond_to?(:tempfile) ? (@file.tempfile || @file) : nil
    io.rewind if io.respond_to?(:rewind)
  end

  private

  def validate_header!(bytes, content_type)
    valid = case content_type
    when "application/pdf"
      bytes.start_with?("%PDF-".b)
    when "image/png"
      bytes.bytesize >= 24 && bytes.start_with?("\x89PNG\r\n\x1A\n".b) && bytes.byteslice(12, 4) == "IHDR".b
    when "image/jpeg"
      bytes.bytesize >= 4 && bytes.start_with?("\xFF\xD8\xFF".b)
    when "image/webp"
      bytes.bytesize >= 12 && bytes.start_with?("RIFF".b) && bytes.byteslice(8, 4) == "WEBP".b
    else
      false
    end

    mismatch! unless valid
  end

  def validate_declared_type!(expected_type)
    declared = @file.content_type.to_s.split(";").first.to_s.strip.downcase
    compatible = [ expected_type, "", "application/octet-stream" ]
    mismatch! unless compatible.include?(declared)
  end

  def mismatch!
    raise InvalidFile, "does not match its file extension. Save or export it again as a PDF, PNG, JPEG, or WebP file."
  end
end
