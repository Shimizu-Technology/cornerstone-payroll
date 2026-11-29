# frozen_string_literal: true

# Generates Home Screen, PWA manifest, and favicon PNG variants from an
# already-validated company logo using libvips.
#
# Safety limits are re-checked on decoded headers before allocating pixels,
# output PNGs strip all metadata chunks, and every variant is bounded in
# output size. libvips is required lazily inside generation paths so booting
# Rails or running non-upload code never fails if libvips is absent.
class TenantLogoVariantGenerator
  WHITE_BG = [ 255, 255, 255 ].freeze
  TRANSPARENT_BG = [ 0, 0, 0, 0 ].freeze
  MAX_VARIANT_BYTES = 1.megabyte
  VARIANT_VERSION = Company::BRAND_LOGO_VARIANT_VERSION

  # canvas: final square PNG edge in pixels
  # inner:  bounding box the logo is fit into (centered inside canvas)
  # opaque: true flattens alpha onto a solid background (required for iOS
  #         apple-touch-icon and maskable icons; safe for dark launchers on any)
  # bg:     :white, :brand, or :transparent
  SPECS = {
    "apple_touch_180" => { canvas: 180, inner: 148, opaque: true, bg: :white },
    "icon_192"        => { canvas: 192, inner: 164, opaque: true, bg: :white },
    "icon_512"        => { canvas: 512, inner: 440, opaque: true, bg: :white },
    # Maskable icons guarantee a centered 80%-diameter circle (409.6px). An
    # inscribed 288x288 box keeps every corner inside that circle regardless of
    # the uploaded logo's aspect ratio.
    "maskable_512"    => { canvas: 512, inner: 288, opaque: true, bg: :brand },
    "favicon_32"      => { canvas: 32,  inner: 32,  opaque: false, bg: :transparent },
    "favicon_48"      => { canvas: 48,  inner: 48,  opaque: false, bg: :transparent }
  }.freeze

  VARIANT_NAMES = SPECS.keys.freeze

  def generate_all(bytes, background_color:)
    load_vips!
    begin
      source = decode_source!(bytes)
      brand_rgb = parse_hex_rgb(background_color)

      SPECS.transform_values do |spec|
        render_variant(source, spec, brand_rgb: brand_rgb)
      end
    rescue ::Vips::Error => e
      Rails.logger.warn("[TenantLogoVariantGenerator] libvips failed to process logo: #{e.message}")
      raise TenantLogoStorageService::InvalidLogo, "That image couldn't be processed. Export it again as a PNG or WebP."
    end
  end

  def generate_maskable(bytes, background_color:)
    load_vips!
    begin
      source = decode_source!(bytes)
      brand_rgb = parse_hex_rgb(background_color)
      render_variant(source, SPECS.fetch("maskable_512"), brand_rgb: brand_rgb)
    rescue ::Vips::Error => e
      Rails.logger.warn("[TenantLogoVariantGenerator] libvips failed to process maskable variant: #{e.message}")
      raise TenantLogoStorageService::InvalidLogo, "That image couldn't be processed. Export it again as a PNG or WebP."
    end
  end

  private

  def load_vips!
    require "image_processing/vips"
  end

  def decode_source!(bytes)
    image = Vips::Image.new_from_buffer(bytes, "", access: :sequential, fail_on: :error)
    validate_dimensions!(image.width, image.height)

    # Convert grayscale/16-bit/CMYK inputs to 8-bit sRGB (3 or 4 bands) before
    # materializing into memory so all 6 variants decode the input once.
    srgb = image.colourspace(:srgb)
    srgb = srgb.extract_band(0, n: srgb.has_alpha? ? 4 : 3) if srgb.bands > 4
    srgb = srgb.cast(:uchar) if srgb.format != :uchar
    srgb.copy_memory
  end

  def validate_dimensions!(width, height)
    if width <= 0 || height <= 0 ||
        width < TenantLogoStorageService::MIN_EDGE || height < TenantLogoStorageService::MIN_EDGE ||
        width > TenantLogoStorageService::MAX_EDGE || height > TenantLogoStorageService::MAX_EDGE ||
        (width * height) > TenantLogoStorageService::MAX_PIXELS
      raise TenantLogoStorageService::InvalidLogo, "The logo dimensions are outside the supported range"
    end
  end

  def render_variant(source, spec, brand_rgb:)
    canvas = spec.fetch(:canvas)
    inner = spec.fetch(:inner)
    resized = source.thumbnail_image(inner, height: inner, size: :both)

    composed = if spec.fetch(:opaque)
      bg = spec.fetch(:bg) == :brand ? brand_rgb : WHITE_BG
      flattened = resized.has_alpha? ? resized.flatten(background: bg) : resized
      left = (canvas - flattened.width) / 2
      top = (canvas - flattened.height) / 2
      flattened.embed(left, top, canvas, canvas, extend: :background, background: bg)
    else
      with_alpha = resized.has_alpha? ? resized : resized.bandjoin(255)
      left = (canvas - with_alpha.width) / 2
      top = (canvas - with_alpha.height) / 2
      with_alpha.embed(left, top, canvas, canvas, extend: :background, background: TRANSPARENT_BG)
    end

    # libvips 8.15 (production and CI) still writes a tEXt chunk with strip,
    # so text, time and Exif chunks are also dropped from the encoded bytes.
    png = without_metadata_chunks(composed.write_to_buffer(".png", strip: true, compression: 6).b)
    if png.bytesize > MAX_VARIANT_BYTES
      raise TenantLogoStorageService::InvalidLogo, "The generated icon is too large. Simplify the logo and try again."
    end
    png
  end

  METADATA_CHUNKS = %w[tEXt zTXt iTXt tIME eXIf].freeze

  def without_metadata_chunks(png)
    signature = TenantLogoStorageService::PNG_SIGNATURE
    return png unless png.start_with?(signature)

    out = signature.dup.b
    offset = signature.bytesize
    while offset + 8 <= png.bytesize
      length = png.byteslice(offset, 4).unpack1("N")
      type = png.byteslice(offset + 4, 4)
      chunk = png.byteslice(offset, length + 12)
      raise TenantLogoStorageService::InvalidLogo, "The generated icon could not be encoded." if chunk.nil? || chunk.bytesize != length + 12

      out << chunk unless METADATA_CHUNKS.include?(type)
      offset += length + 12
      break if type == "IEND"
    end
    out
  end

  def parse_hex_rgb(hex)
    safe = TenantSubdomainRegistry.hex_color(hex) || EmployeeEmails::Brand::FALLBACK_COLOR
    safe.delete_prefix("#").scan(/../).map { |pair| pair.to_i(16) }
  end
end
