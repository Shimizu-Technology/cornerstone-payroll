# frozen_string_literal: true

class TenantSiteMediaAsset < ApplicationRecord
  belongs_to :tenant_site
  belongs_to :uploaded_by, class_name: "User", optional: true
  validates :kind, inclusion: { in: %w[photo hero_video] }
  validates :alt_text, presence: true, if: -> { kind == "photo" }
  validates :alt_text, :caption, length: { maximum: 300 }
  validate do
    %i[alt_text caption].each do |field|
      errors.add(field, "cannot contain HTML or scripts") if WebsitePageSchema.unsafe_text?(self[field])
    end
  end

  def manifest
    slice(:id, :storage_key, :sha256, :content_type, :byte_size, :width, :height, :alt_text, :kind, :caption)
      .merge("bundle_path" => "/assets/media/#{sha256}.#{content_type.split('/').last}")
  end

  def self.references_in(data)
    case data
    when Array then data.flat_map { |item| references_in(item) }
    when Hash
      data.flat_map do |key, value|
        if key.to_s.end_with?("media_asset_id") && !value.nil?
          [ [ value, key.to_s == "video_media_asset_id" ? "hero_video" : "photo" ] ]
        else
          references_in(value)
        end
      end
    else []
    end
  end

  def self.resolve(site, data)
    refs = references_in(data).uniq
    return [] if refs.empty?
    return unless site&.persisted? && refs.all? { |id, _| id.is_a?(Integer) && id.between?(1, 2**63 - 1) }

    assets = site.media_assets.where(id: refs.map(&:first)).order(:id).to_a
    assets if assets.map { |item| [ item.id, item.kind ] }.sort == refs.sort
  end

  def self.usage(site)
    sources = { "Branding" => site.branding, "Social sharing" => site.seo_metadata }
    site.pages.pluck(:slug, :sections).each { |slug, sections| sources["Page /#{slug.delete_prefix('/')}"] = sections }
    refs = Hash.new { |hash, id| hash[id] = [] }
    sources.each { |name, data| references_in(data).each { |id, _| refs[id] << name } }
    releases = site.releases.where(status: "building").or(
      site.releases.where(status: WebsiteReleaseService::ROLLBACK_SOURCES).where.not(published_at: nil)
    )
    releases.where("snapshot -> 'media' <> '[]'::jsonb").pluck(:version_number, Arel.sql("snapshot -> 'media'")).each do |version, entries|
      entries.each { |entry| refs[entry["id"]] << "Release #{version}" }
    end
    refs
  end
end
