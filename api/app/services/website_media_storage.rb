# frozen_string_literal: true

require "marcel"

class WebsiteMediaStorage
  class Invalid < StandardError; end

  class Unavailable < StandardError; end

  MAX_EDGE = 4096
  MAX_PIXELS = 16_000_000
  LIMITS = { "photo" => 8.megabytes, "hero_video" => 6.megabytes }.freeze

  def initialize(storage: R2StorageService.new)
    @storage = storage
  end

  def attach!(site:, file:, kind:, metadata:, user:)
    limit = LIMITS[kind]
    raise Invalid, "Choose a photo or hero video" unless limit && file.respond_to?(:read)

    bytes = file.read(limit + 1).to_s.b
    raise Invalid, "Choose a file up to #{limit / 1.megabyte} MB" unless bytes.bytesize.between?(1, limit)
    raise Invalid, "Invalid media content" if bytes.match?(%r{<\s*(?:!doctype|html|script|svg|iframe|body)\b}in)

    type = Marcel::MimeType.for(StringIO.new(bytes))
    if kind == "photo"
      load_vips!
      bytes, width, height = photo(bytes, type)
      type = "image/webp"
    else
      type = video_type(bytes, type)
    end
    key = StagingStoragePolicy.new_key("website-media/#{site.id}/#{SecureRandom.uuid}.#{type.split('/').last}")
    asset = site.media_assets.build(**metadata, organization_id: site.organization_id, company_id: site.company_id,
      uploaded_by: user, kind: kind, storage_key: key, content_type: type, byte_size: bytes.bytesize,
      sha256: Digest::SHA256.hexdigest(bytes), width: width, height: height,
      original_filename: file.respond_to?(:original_filename) ? File.basename(file.original_filename.to_s).first(255) : nil)
    asset.validate!
    @storage.upload_immutable_private(key, StringIO.new(bytes), content_type: type)
    uploaded = true
    site.with_lock do
      raise Invalid, "Each website can have up to 40 files" if site.media_assets.count >= 40
      if kind == "hero_video" && site.media_assets.where(kind: kind).count >= 4
        raise Invalid, "Each website can have up to four hero videos"
      end
      asset.save!
      yield asset if block_given?
    end
    asset
  rescue StandardError
    begin
      @storage.delete(key) if uploaded
    rescue StandardError => cleanup_error
      PayrollTelemetry.log(:warn, "website_media_storage_delete_failed",
        tenant_site_id: site.id, storage_key: key, error_class: cleanup_error.class.name)
    end
    raise
  end

  def self.load(entry)
    bytes = R2StorageService.new.download_with_limit(entry.fetch("storage_key"), max_bytes: 6.megabytes)
    raise WebsiteStaticBundle::Invalid, "Media unavailable" unless bytes && Digest::SHA256.hexdigest(bytes) == entry.fetch("sha256")

    bytes.b
  rescue R2StorageService::DownloadError, R2StorageService::ConfigurationError, Aws::S3::Errors::ServiceError
    raise WebsiteStaticBundle::Invalid, "Media unavailable"
  end

  private

  def video_type(bytes, type)
    if bytes[4, 4] == "ftyp" && bytes.unpack1("N").between?(16, bytes.size) && type == "video/mp4"
      return type
    end
    if bytes.start_with?("\x1A\x45\xDF\xA3".b) && bytes.first(256).include?("\x42\x82\x84webm".b) &&
        %w[video/webm video/x-matroska application/x-matroska].include?(type)
      return "video/webm"
    end

    raise Invalid, "Choose an MP4 or WebM video"
  end

  def load_vips!
    require "vips"
  rescue LoadError, StandardError
    raise Unavailable, "Image processing is temporarily unavailable"
  end

  def photo(bytes, type)
    image = decode(bytes, type)
    if image.width > MAX_EDGE || image.height > MAX_EDGE || image.width * image.height > MAX_PIXELS
      raise Invalid, "Choose an image up to 4096 pixels per side and 16 megapixels"
    end
    image = image.autorot
    longest = [ image.width, image.height ].max
    image = image.resize(1600.0 / longest) if longest > 1600
    [ 82, 65, 45 ].each do |quality|
      output = image.webpsave_buffer(Q: quality, strip: true)
      return [ output, image.width, image.height ] if output.bytesize <= 1.5.megabytes
    end
    raise Invalid, "Choose a smaller photo"
  rescue Vips::Error
    raise Invalid, "Choose a readable JPEG, PNG or WebP image"
  end

  def decode(bytes, type)
    message = "Choose a still JPEG, PNG or WebP image"
    case type
    when "image/png"
      raise Invalid, message unless bytes.end_with?("IEND\xAE\x42\x60\x82".b) && !bytes.include?("acTL")
      Vips::Image.pngload_buffer(bytes, fail_on: :error)
    when "image/jpeg"
      raise Invalid, message unless bytes.end_with?("\xff\xd9".b)
      Vips::Image.jpegload_buffer(bytes, fail_on: :error)
    when "image/webp"
      raise Invalid, message if bytes[12, 4] == "VP8X" && bytes.getbyte(20).to_i.anybits?(2)
      raise Invalid, message unless bytes[4, 4].unpack1("V") == bytes.size - 8 && !bytes.include?("ANIM")
      Vips::Image.webpload_buffer(bytes, fail_on: :error)
    else
      raise Invalid, message
    end
  end
end
