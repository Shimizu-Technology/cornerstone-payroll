# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Training website preview and release parity" do
  it "renders the same static files consumed by the browser contract" do
    pages = WebsitePageSchema.training_pages.map(&:deep_stringify_keys)
    pages << { "page_key" => "custom-1", "title" => "Field notes", "slug" => "field-notes", "position" => 4,
      "sections" => [ { "type" => "photo_gallery", "items" => [ { "alt" => "Trail marker", "media_asset_id" => 1 } ] },
        { "type" => "video_embed", "title" => "On location", "video_url" => "https://vimeo.com/123456789" } ] }
    site = {
      "site_host_label" => "harbor-finch", "template_key" => "employer_business",
      "branding" => { "display_name" => "Harbor Finch Expeditions", "layout_style" => "training_and_tours",
        "social_links" => [ { "platform" => "instagram", "url" => "https://instagram.com/example" } ] },
      "seo_metadata" => { "favicon_media_asset_id" => 1, "og_image_media_asset_id" => 1,
        "schema_type" => "EducationalOrganization", "analytics_provider" => "ga4", "analytics_id" => "G-ABC123" }
    }
    icon = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
    digest = Digest::SHA256.hexdigest(icon)
    path = "/assets/media/#{digest}.png"
    media = [ { "id" => 1, "kind" => "photo", "sha256" => digest, "bundle_path" => path, "byte_size" => icon.bytesize } ]
    snapshot = { "format" => 5, "site" => site, "pages" => pages, "media" => media, "generated_at" => "2026-12-01T00:00:00Z",
      "hosts" => { "canonical" => "example.com" }, "api_origin" => "https://forms.example.com" }
    bundle = WebsiteStaticBundle.build(snapshot, media_loader: ->(_) { icon })
    expect(WebsiteStaticBundle.build_manifest(snapshot).sha256).to eq(bundle.sha256)
    # Worst case for the lightest end of the hero gradient over a white pixel.
    expect(WebsiteStaticBundle::PageRenderer.contrast_ratio("#64707a", "#ffffff")).to be >= 4.5
    bundle.files.select { |name, _| name.end_with?(".html") }.each_value do |html|
      expect(html).not_to match(%r{r2\.cloudflarestorage|X-Amz-|/api/v1/(?!public/website_forms)})
      doc = Nokogiri::HTML(html)
      expect(doc.at_css('link[rel="icon"]')["href"]).to eq(path)
      expect(doc.at_css('meta[property="og:image"]')["content"]).to eq("https://example.com#{path}")
      data = JSON.parse(doc.at_css('script[type="application/ld+json"]').text)
      expect(data).to include("@type" => "EducationalOrganization", "sameAs" => [ "https://instagram.com/example" ])
    end
    fixture = Rails.root.join("../web/e2e/fixtures/website-training.json")
    files = bundle.files.slice("/index.html", "/services/index.html", "/about/index.html", "/contact/index.html",
      "/field-notes/index.html", "/assets/site.css", "/assets/site.js", "/assets/analytics.js", "/_headers")
    files[path] = Base64.strict_encode64(bundle.files.fetch(path))
    fixture.write(JSON.pretty_generate(files) + "\n") if ENV["UPDATE_WEBSITE_PARITY"] == "1"
    expect(JSON.parse(fixture.read)).to eq(files) if fixture.dirname.exist?
  end
end
