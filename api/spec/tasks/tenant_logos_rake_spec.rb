# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "tenant_logos:backfill_variants rake task" do
  let(:organization) { create(:organization) }
  let(:company_with_logo) { create(:company, organization: organization, name: "Harbor Demo", branding: { "primary_color" => "#214f44" }) }
  let(:company_without_logo) { create(:company, organization: organization, name: "No Logo Co") }
  let(:storage) { R2StorageService.new }

  before do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
    Rails.application.load_tasks unless Rake::Task.task_defined?("tenant_logos:backfill_variants")
  end

  def run_task
    task = Rake::Task["tenant_logos:backfill_variants"]
    task.reenable
    task.invoke
  end

  it "generates variants for existing logos and is idempotent on rerun" do
    # Seed a legacy logo that was uploaded before variants existed.
    bytes = TenantLogoStorageService.new.clean(StringIO.new(png_logo(width: 160, height: 80))).first
    sha = Digest::SHA256.hexdigest(bytes)
    key = "tenant-brand/company-#{company_with_logo.id}/#{sha}-legacy01.png"
    storage.upload(key, StringIO.new(bytes), content_type: "image/png")
    company_with_logo.update!(
      brand_logo_storage_key: key,
      brand_logo_content_type: "image/png",
      brand_logo_sha256: sha,
      brand_logo_byte_size: bytes.bytesize,
      brand_logo_variants: {}
    )
    company_without_logo

    expect { run_task }.to output(/company=#{company_with_logo.id} updated.*updated=1 skipped=0 failed=0/m).to_stdout
    company_with_logo.reload
    expect(company_with_logo.brand_logo_variants_ready?).to be(true)
    expect(company_with_logo.brand_logo_maskable_bg).to eq("#214f44")
    first_variants = company_with_logo.brand_logo_variants.dup

    # Second run is a no-op and keeps the same stored keys.
    expect { run_task }.to output(/company=#{company_with_logo.id} skipped.*updated=0 skipped=1 failed=0/m).to_stdout
    expect(company_with_logo.reload.brand_logo_variants).to eq(first_variants)
    expect(company_without_logo.reload.brand_logo_variants).to eq({})
  end
end
