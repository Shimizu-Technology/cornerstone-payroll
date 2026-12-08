# frozen_string_literal: true

require "digest"
require "marcel"
require "securerandom"

module ReleaseNotes
  # Validates, stores, and retrieves private screenshots for release notes in
  # R2/local storage. Never returns public bucket URLs; callers serve bytes
  # only through authenticated endpoints that verify note visibility.
  class ScreenshotStorageService
    class InvalidImage < StandardError; end
    class ImageProcessorUnavailable < StandardError; end

    MAX_BYTES = ReleaseNoteScreenshot::MAX_BYTES
    MAX_EDGE = 4_096
    MAX_PIXELS = 16_000_000
    ALLOWED_CONTENT_TYPES = ReleaseNoteScreenshot::ALLOWED_CONTENT_TYPES
    PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b
    WEBP_ANIMATION_FLAG = 0x02

    def initialize(storage: R2StorageService.new)
      @storage = storage
    end

    def attach!(note:, file:, caption:, uploaded_by: nil)
      staged = upload_staged!(
        organization_id: note.organization_id,
        note_id: note.id,
        file: file,
        caption: caption
      )

      begin
        record_attachment!(note: note, staged: staged, uploaded_by: uploaded_by)
      rescue StandardError
        delete_object(staged[:storage_key])
        raise
      end
    end

    def upload_staged!(organization_id:, note_id:, file:, caption:)
      cleaned_caption = caption.to_s.strip
      raise InvalidImage, "Caption (alt text) is required for screenshots" if cleaned_caption.blank?
      raise InvalidImage, "Caption must be 300 characters or fewer" if cleaned_caption.length > 300

      validated = validate_file!(file)
      if ENV["R2_PUBLIC_URL"].present?
        raise R2StorageService::ConfigurationError,
          "Release note screenshots require a private R2 bucket (R2_PUBLIC_URL must not be set)"
      end

      ext = ReleaseNoteScreenshot::EXTENSIONS.fetch(validated[:content_type])
      key = StagingStoragePolicy.new_key(
        "release-notes/organization-#{organization_id}/note-#{note_id}/#{SecureRandom.uuid}.#{ext}"
      )

      @storage.upload_immutable_private(
        key,
        StringIO.new(validated[:bytes]),
        content_type: validated[:content_type]
      )

      {
        storage_key: key,
        caption: cleaned_caption,
        content_type: validated[:content_type],
        byte_size: validated[:bytes].bytesize,
        sha256: validated[:sha256],
        original_filename: validated[:original_filename],
        width: validated[:width],
        height: validated[:height]
      }
    end

    def record_attachment!(note:, staged:, uploaded_by: nil)
      next_position = (note.release_note_screenshots.maximum(:position) || -1) + 1
      note.release_note_screenshots.create!(
        organization_id: note.organization_id,
        uploaded_by: uploaded_by,
        caption: staged.fetch(:caption),
        position: next_position,
        storage_key: staged.fetch(:storage_key),
        content_type: staged.fetch(:content_type),
        byte_size: staged.fetch(:byte_size),
        sha256: staged.fetch(:sha256),
        original_filename: staged.fetch(:original_filename),
        width: staged[:width],
        height: staged[:height]
      )
    end

    def download(screenshot)
      return nil unless screenshot&.storage_key.present?

      bytes = @storage.download_with_limit(screenshot.storage_key, max_bytes: MAX_BYTES)
      return nil unless bytes
      return nil unless Digest::SHA256.hexdigest(bytes) == screenshot.sha256

      bytes
    end

    def delete_object!(key)
      @storage.delete(key) if key.present?
    end

    def delete_object(key)
      delete_object!(key)
    rescue StandardError => e
      Rails.logger.warn("[ReleaseNotes::ScreenshotStorage] Failed to delete #{key}: #{e.class}: #{e.message}")
    end

    # Deletes an uncommitted upload after a failed or rejected attach. If the
    # immediate R2 delete fails, persists a retryable cleanup row. Never deletes
    # a key referenced by a committed ReleaseNoteScreenshot.
    def reconcile_uncommitted!(organization_id:, storage_key:)
      return if storage_key.blank?
      return if ReleaseNoteScreenshot.exists?(storage_key: storage_key)

      delete_object!(storage_key)
    rescue StandardError => e
      begin
        ReleaseNoteScreenshotCleanup.find_or_create_by!(
          organization_id: organization_id,
          storage_key: storage_key
        )
      rescue StandardError => persistence_error
        Rails.logger.error(
          "[ReleaseNotes::ScreenshotStorage] Failed to persist cleanup for #{storage_key}: #{persistence_error.class.name}"
        )
      end
      Rails.logger.warn(
        "[ReleaseNotes::ScreenshotStorage] Deferred uncommitted screenshot cleanup for #{storage_key}: #{e.class}: #{e.message}"
      )
    end

    def validate_file!(file)
      raise InvalidImage, "Choose a PNG, JPEG, or WebP screenshot" unless file.respond_to?(:read)
      if file.respond_to?(:size) && file.size.to_i > MAX_BYTES
        raise InvalidImage, "Screenshots must be 5 MB or smaller"
      end

      file.rewind if file.respond_to?(:rewind)
      bytes = file.read(MAX_BYTES + 1).to_s.b
      file.rewind if file.respond_to?(:rewind)

      raise InvalidImage, "That screenshot file is empty" if bytes.empty?
      raise InvalidImage, "Screenshots must be 5 MB or smaller" if bytes.bytesize > MAX_BYTES

      detected = Marcel::MimeType.for(StringIO.new(bytes))
      unless ALLOWED_CONTENT_TYPES.include?(detected)
        raise InvalidImage, "Upload a PNG, JPEG, or WebP image"
      end

      width, height = extract_dimensions!(bytes, detected)
      validate_dimensions!(width, height)
      width, height = decode_image!(bytes, detected)
      validate_dimensions!(width, height)

      original_name = if file.respond_to?(:original_filename) && file.original_filename.present?
        File.basename(file.original_filename.to_s).strip.first(255)
      else
        "screenshot.#{ReleaseNoteScreenshot::EXTENSIONS.fetch(detected)}"
      end

      {
        bytes: bytes,
        content_type: detected,
        sha256: Digest::SHA256.hexdigest(bytes),
        original_filename: original_name.presence || "screenshot.png",
        width: width,
        height: height
      }
    end

    private

    def load_vips!
      require "vips"
    rescue LoadError, StandardError => e
      Rails.logger.error("[ReleaseNotes::ScreenshotStorage] libvips unavailable: #{e.class}: #{e.message}")
      raise ImageProcessorUnavailable, "Screenshot image processing is temporarily unavailable"
    end

    def decode_image!(bytes, content_type)
      load_vips!

      image = case content_type
      when "image/png"
        Vips::Image.pngload_buffer(bytes, access: :sequential, fail_on: :truncated)
      when "image/jpeg"
        Vips::Image.jpegload_buffer(bytes, access: :sequential, fail_on: :truncated)
      when "image/webp"
        Vips::Image.webpload_buffer(bytes, access: :sequential, fail_on: :truncated)
      else
        raise InvalidImage, "Upload a PNG, JPEG, or WebP image"
      end

      if content_type == "image/webp" && image.get_typeof("n-pages") != 0 && image.get("n-pages").to_i > 1
        raise InvalidImage, "Animated WebP images are not supported. Upload a still PNG, JPEG, or WebP screenshot."
      end

      validate_dimensions!(image.width, image.height)
      image.avg
      [ image.width, image.height ]
    rescue StandardError => e
      if defined?(::Vips::Error) && e.is_a?(::Vips::Error)
        raise InvalidImage, "That image could not be read. Export it as PNG, JPEG, or WebP and try again."
      end

      raise
    end

    def validate_dimensions!(width, height)
      unless width&.positive? && height&.positive?
        raise InvalidImage, "That image could not be read. Export it as PNG, JPEG, or WebP and try again."
      end
      if width > MAX_EDGE || height > MAX_EDGE || width * height > MAX_PIXELS
        raise InvalidImage, "Screenshots must be at most #{MAX_EDGE} pixels on each side"
      end
    end

    def extract_dimensions!(bytes, content_type)
      case content_type
      when "image/png"
        png_dimensions(bytes)
      when "image/jpeg"
        jpeg_dimensions(bytes)
      when "image/webp"
        webp_dimensions!(bytes)
      else
        raise InvalidImage, "Upload a PNG, JPEG, or WebP image"
      end
    end

    def png_dimensions(bytes)
      return [] unless bytes.start_with?(PNG_SIGNATURE) && bytes.bytesize >= 24 && bytes.byteslice(12, 4) == "IHDR"

      bytes.byteslice(16, 8).unpack("N2")
    end

    def jpeg_dimensions(bytes)
      return [] unless bytes.start_with?("\xFF\xD8".b)

      offset = 2
      while offset + 4 <= bytes.bytesize
        offset += 1 while offset < bytes.bytesize && bytes.getbyte(offset) == 0xFF
        marker = bytes.getbyte(offset)
        break unless marker

        offset += 1
        next if marker == 0x01 || (0xD0..0xD9).cover?(marker)

        length = bytes.byteslice(offset, 2)&.unpack1("n")
        break unless length && length >= 2 && offset + length <= bytes.bytesize

        if [ 0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF ].include?(marker)
          return bytes.byteslice(offset + 3, 4).unpack("n2").reverse if length >= 7
        end
        offset += length
      end
      []
    end

    def webp_dimensions!(bytes)
      return [] unless bytes.bytesize >= 30 && bytes.byteslice(0, 4) == "RIFF" && bytes.byteslice(8, 4) == "WEBP"

      chunk_type = bytes.byteslice(12, 4)
      case chunk_type
      when "VP8 "
        return [] unless bytes.byteslice(23, 3) == "\x9D\x01\x2A".b

        bytes.byteslice(26, 4).unpack("v2").map { |v| v & 0x3FFF }
      when "VP8L"
        return [] unless bytes.getbyte(20) == 0x2F

        bits = bytes.byteslice(21, 4).unpack1("V")
        [ (bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1 ]
      when "VP8X"
        flags = bytes.getbyte(20)
        raise InvalidImage, "Animated WebP images are not supported. Upload a still PNG, JPEG, or WebP screenshot." if flags.anybits?(WEBP_ANIMATION_FLAG)

        width = (bytes.byteslice(24, 3) + "\0".b).unpack1("V") + 1
        height = (bytes.byteslice(27, 3) + "\0".b).unpack1("V") + 1
        [ width, height ]
      else
        []
      end
    end
  end
end
