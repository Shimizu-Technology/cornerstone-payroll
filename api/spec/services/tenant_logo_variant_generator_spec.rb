# frozen_string_literal: true

require "rails_helper"

RSpec.describe TenantLogoVariantGenerator do
  subject(:generator) { described_class.new }

  def png_dimensions(bytes)
    img = Vips::Image.new_from_buffer(bytes, "")
    [ img.width, img.height, img.bands ]
  end

  def png_chunk_types(png)
    offset = 8
    types = []
    while offset < png.bytesize
      length = png.byteslice(offset, 4).unpack1("N")
      types << png.byteslice(offset + 4, 4)
      offset += 12 + length
    end
    types
  end

  it "drops text, time and Exif chunks that a libvips version keeps despite strip" do
    chunk = lambda do |type, data|
      [ data.bytesize ].pack("N") + type + data + [ Zlib.crc32(type + data) ].pack("N")
    end
    encoded = TenantLogoStorageService::PNG_SIGNATURE.dup.b +
      chunk.call("IHDR", [ 1, 1, 8, 0, 0, 0, 0 ].pack("NNCCCCC")) +
      chunk.call("tEXt", "Comment\0Jordan Example".b) +
      chunk.call("tIME", [ 2026, 11, 29, 0, 0, 0 ].pack("nCCCCC")) +
      chunk.call("IDAT", Zlib::Deflate.deflate("\0\0".b)) +
      chunk.call("IEND", "".b)

    cleaned = generator.send(:without_metadata_chunks, encoded)

    expect(png_chunk_types(cleaned)).to eq(%w[IHDR IDAT IEND])
    expect(cleaned).not_to include("Jordan Example")
  end

  it "generates all six PNG variants at exact sizes with metadata stripped" do
    variants = generator.generate_all(png_logo(width: 240, height: 100, metadata: true), background_color: "#214f44")

    expect(variants.keys).to match_array(described_class::VARIANT_NAMES)
    expect(png_dimensions(variants.fetch("apple_touch_180"))).to eq([ 180, 180, 3 ])
    expect(png_dimensions(variants.fetch("icon_192"))).to eq([ 192, 192, 3 ])
    expect(png_dimensions(variants.fetch("icon_512"))).to eq([ 512, 512, 3 ])
    expect(png_dimensions(variants.fetch("maskable_512"))).to eq([ 512, 512, 3 ])
    expect(png_dimensions(variants.fetch("favicon_32"))).to eq([ 32, 32, 4 ])
    expect(png_dimensions(variants.fetch("favicon_48"))).to eq([ 48, 48, 4 ])

    variants.each do |name, bytes|
      expect(bytes.start_with?(TenantLogoStorageService::PNG_SIGNATURE)).to be(true), name
      expect(png_chunk_types(bytes)).not_to include("tEXt", "eXIf", "tIME", "iTXt", "zTXt")
      expect(bytes).not_to include("Jordan Example", "GPS")
    end

    # apple_touch_180 pads a wide logo on solid white; maskable_512 uses the brand background.
    apple = Vips::Image.new_from_buffer(variants.fetch("apple_touch_180"), "")
    expect(apple.getpoint(0, 0).map(&:round)).to eq([ 255, 255, 255 ])

    maskable = Vips::Image.new_from_buffer(variants.fetch("maskable_512"), "")
    expect(maskable.getpoint(0, 0).map(&:round)).to eq([ 0x21, 0x4F, 0x44 ])
    expect(maskable.getpoint(256, 256).map(&:round)).to eq([ 0x18, 0x98, 0xCF ])
  end

  it "generates variants from every real PNG and WebP encoder fixture" do
    %w[palette.png interlaced.png gray16.png lossless.webp lossy.webp lossy-alpha.webp].each do |fixture|
      variants = generator.generate_all(brand_logo_fixture(fixture), background_color: "#194baa")
      expect(variants.keys).to match_array(described_class::VARIANT_NAMES), fixture
      expect(png_dimensions(variants.fetch("apple_touch_180")).first(2)).to eq([ 180, 180 ]), fixture
      expect(png_dimensions(variants.fetch("maskable_512")).first(2)).to eq([ 512, 512 ]), fixture
    end
  end

  it "rejects images outside dimension limits or with corrupt data" do
    expect { generator.generate_all(png_logo(width: 16, height: 16), background_color: "#194baa") }
      .to raise_error(TenantLogoStorageService::InvalidLogo, /dimensions/)
    expect { generator.generate_all(png_logo(width: 2401, height: 40, metadata: false), background_color: "#194baa") }
      .to raise_error(TenantLogoStorageService::InvalidLogo, /dimensions/)
    expect { generator.generate_all("not an image".b, background_color: "#194baa") }
      .to raise_error(TenantLogoStorageService::InvalidLogo, /couldn't be processed/)
  end

  it "keeps Company::BRAND_LOGO_VARIANTS aligned and boots without libvips for non-generating code paths" do
    expect(Company::BRAND_LOGO_VARIANTS).to eq(described_class::VARIANT_NAMES)

    script = <<~RUBY
      require "tmpdir"
      require "fileutils"
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "image_processing"))
        File.write(File.join(dir, "image_processing", "vips.rb"), 'raise LoadError, "Could not open library libvips.so.42"')
        $LOAD_PATH.unshift(dir)
        require_relative "config/environment"
        raise "variant mismatch" unless Company::BRAND_LOGO_VARIANTS == TenantLogoVariantGenerator::VARIANT_NAMES
        begin
          TenantLogoVariantGenerator.new.generate_all("bytes", background_color: "#194baa")
          raise "expected LoadError"
        rescue LoadError => e
          raise "unexpected error: \#{e.message}" unless e.message.include?("libvips.so.42")
        end
        puts "NO_VIPS_BOOT_OK"
      end
    RUBY

    output = IO.popen([ RbConfig.ruby, "-e", script ], chdir: Rails.root.to_s, err: [ :child, :out ], &:read)
    expect($?.exitstatus).to eq(0), output
    expect(output).to include("NO_VIPS_BOOT_OK")
  end
end
