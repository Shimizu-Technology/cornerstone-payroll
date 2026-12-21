# frozen_string_literal: true

require "rails_helper"
require "vips"

RSpec.describe WebsiteMediaStorage do
  let(:storage) { instance_double(R2StorageService, upload_immutable_private: true, delete: true) }
  let(:service) { described_class.new(storage: storage) }
  let(:org) { create(:organization) }
  let(:site) { TenantSite.create!(organization: org, site_host_label: "harbor-finch", template_key: "employer_business") }

  def upload(bytes, kind = "photo")
    service.attach!(site: site, file: StringIO.new(bytes), kind: kind, metadata: { alt_text: "Sample" }, user: nil)
  end

  it "stores stripped bounded WebP and cleans up a failed write" do
    TenantScope.with_website_org(org.id) do
      image = Vips::Image.black(2400, 1200)
      %w[png jpg webp].each do |ext|
        asset = upload(image.write_to_buffer(".#{ext}"))
        expect([ asset.width, asset.height, asset.content_type ]).to eq([ 1600, 800, "image/webp" ])
      end
      allow(site).to receive(:with_lock).and_raise(ActiveRecord::RecordNotSaved)
      expect { upload(image.pngsave_buffer) }.to raise_error(ActiveRecord::RecordNotSaved)
      expect(storage).to have_received(:delete).once
    end
  end

  it "bounds the longest side of portrait photos" do
    TenantScope.with_website_org(org.id) do
      expect(upload(Vips::Image.black(1200, 2400).pngsave_buffer)).to have_attributes(width: 800, height: 1600)
    end
  end

  it "preserves the database error if cleanup also fails" do
    TenantScope.with_website_org(org.id) do
      allow(site).to receive(:with_lock).and_raise(ActiveRecord::RecordNotSaved)
      allow(storage).to receive(:delete).and_raise(R2StorageService::UploadError)
      allow(PayrollTelemetry).to receive(:log)
      expect { upload(Vips::Image.black(20, 20).pngsave_buffer) }.to raise_error(ActiveRecord::RecordNotSaved)
      expect(PayrollTelemetry).to have_received(:log).with(:warn, "website_media_storage_delete_failed", hash_including(tenant_site_id: site.id))
    end
  end

  it "treats missing storage configuration as unavailable media" do
    allow(R2StorageService).to receive(:new).and_raise(R2StorageService::ConfigurationError)
    expect { described_class.load("storage_key" => "website-media/sample") }.to raise_error(WebsiteStaticBundle::Invalid)
  end

  it "rejects oversized inputs, markup, trailing payloads, animated and oversized images" do
    TenantScope.with_website_org(org.id) do
      image = Vips::Image.black(20, 20)
      [ "<svg/>", "<html>", image.pngsave_buffer + "payload", image.jpegsave_buffer + "<script>",
        Vips::Image.black(4097, 1).pngsave_buffer, Vips::Image.black(4010, 4000).pngsave_buffer,
        image.join(image + 255, :vertical).webpsave_buffer(page_height: 20), "x" * (8.megabytes + 1) ].each do |bytes|
        expect { upload(bytes) }.to raise_error(described_class::Invalid)
      end
      expect(storage).not_to have_received(:upload_immutable_private)
    end
  end

  it "checks both container signatures and the size and site caps" do
    TenantScope.with_website_org(org.id) do
      mp4 = [ 24 ].pack("N") + "ftypisom" + "\0" * 4 + "isomiso2"
      webm = "\x1A\x45\xDF\xA3\x87\x42\x82\x84webm".b
      [ "ftyp", "<html>", mp4.ljust(6.megabytes + 1) ].each do |bytes|
        expect { upload(bytes, "hero_video") }.to raise_error(described_class::Invalid)
      end
      [ mp4, webm, mp4, webm ].each { |bytes| upload(bytes, "hero_video") }
      expect { upload(mp4, "hero_video") }.to raise_error(described_class::Invalid, /four/)
      36.times do |index|
        site.media_assets.create!(organization_id: org.id, kind: "photo", alt_text: "Sample",
          storage_key: "website-media/sample-#{index}", byte_size: 12, sha256: "0" * 64, content_type: "image/webp")
      end
      expect { upload(mp4, "hero_video") }.to raise_error(described_class::Invalid, /40/)
    end
  end
end
