# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261221140000_create_tenant_site_media_assets")

RSpec.describe CreateTenantSiteMediaAssets do
  it "refuses to roll back a populated library even under forced isolation" do
    org = create(:organization)
    TenantScope.with_website_org(org.id) do
      site = TenantSite.create!(organization: org, site_host_label: "harbor-finch", template_key: "employer_business")
      asset = site.media_assets.create!(organization_id: org.id, kind: "photo", alt_text: "Sample",
        content_type: "image/webp", sha256: "a" * 64, byte_size: 20, storage_key: "website-media/sample")
      expect do
        ActiveRecord::Base.connection.transaction(requires_new: true) do
          ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /website_media_must_be_empty/)
      expect(asset.reload.alt_text).to eq("Sample")
    end
  end
end
