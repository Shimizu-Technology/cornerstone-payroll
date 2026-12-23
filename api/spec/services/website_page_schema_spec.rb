# frozen_string_literal: true

require "rails_helper"

RSpec.describe WebsitePageSchema do
  it "bounds the standalone roster and validates accessible portraits" do
    member = { "name" => "Sample", "role" => "Guide", "image_url" => "https://images.example.test/photo", "image_alt" => "Guide", "featured" => true }
    section = { type: "team_roster", items: [ member ] * 36 }
    described_class::TEMPLATES.each do |template|
      expect(described_class.validate_sections([ section ], template_key: template)).to be_empty
    end
    [ nil, "", " " ].each do |url|
      without_photo = member.except("image_alt").merge("image_url" => url)
      expect(described_class.validate_sections([ section.merge(items: [ without_photo ]) ])).to be_empty
    end
    [ [], [ member ] * 37 ].each { |items| expect(described_class.validate_sections([ section.merge(items: items) ])).not_to be_empty }
    { "name" => "", "role" => "x" * 121, "image_alt" => "", "featured" => "true", "bio" => "<script>", "group" => "x" * 81,
      "credentials" => "x" * 201, "image_url" => "/relative" }.each do |key, value|
      expect(described_class.validate_sections([ section.merge(items: [ member.merge(key => value) ]) ])).not_to be_empty
    end
  end

  it "rejects ambiguous social URLs, malformed numbers and unsafe topics" do
    %w[https://user@x.com https://x.com.evil.test https://x.com/../profile https://x.com/%2e%2e/profile http://x.com javascript:x data:x].each do |url|
      expect(described_class.social_link?("platform" => "x", "url" => url)).to be(false)
    end
    expect(described_class.social_link?("platform" => "google_maps", "url" => "https://www.google.com/maps/place/Studio")).to be(true)
    expect(described_class.social_link?("platform" => "google_maps", "url" => "https://www.google.com/search")).to be(false)
    expect(described_class.social_link?("platform" => "whatsapp", "url" => "https://wa.me/+16715550100")).to be(false)
    phone = { "label" => "Studio", "number" => "+1 (671) 555-0100", "whatsapp" => true }
    expect(described_class.directory_phone?(phone)).to be(true)
    %w[123 1234567890123456 1234567x].each { |n| expect(described_class.directory_phone?(phone.merge("number" => n))).to be(false) }
    [ [ "X" ], [ "X" * 81 ], [ "Topic" ] * 13, [ "<b>Topic</b>" ] ].each do |topics|
      expect(described_class.validate_sections([ { type: "form_embed", form_kind: "contact", topics: topics } ])).not_to be_empty
    end
  end

  it "limits sites to twelve pages and excludes reserved and malformed routes" do
    expect(described_class::MAX_PAGES_PER_SITE).to eq(12)
    expect(described_class.custom_slug?("summer-2027")).to be(true)
    (%w[admin tax payroll assets 404 intake resources contact portal a A1 a--b a/b] + [ "a" * 61 ]).each do |slug|
      expect(described_class.custom_key?(slug)).to be(false) unless slug == "resources"
      expect(described_class.custom_slug?(slug)).to be(false)
    end
  end

  it "accepts only direct application destinations and keeps mail links exclusive to jobs" do
    job = { title: "Instructor", summary: "Teach workshops" }
    sections = [ { type: "jobs_list", items: [ job ] } ]
    %w[mailto:jobs+training@example.test https://example.test/apply /apply].each do |url|
      job[:apply_url] = url
      expect(described_class.validate_sections(sections)).to be_empty
    end
    expect(described_class.valid_link_url?("mailto:jobs@example.test")).to be(false)
    (%w[mailto:user@example.com?subject=x mailto:bad mailto:jobs%0d%0a@example.test mailto:a,b@example.test
        //example.test http://example.test /a/../b /%2e%2e/x javascript:x data:x vbscript:x] +
        [ "mailto: jobs@example.test", "mailto:jobs@example.test\r\n" ]).each do |url|
      job[:apply_url] = url
      expect(described_class.validate_sections(sections).join).to include("apply_url"), url
    end
  end

  it "validates service details and job summaries and links on custom pages" do
    card = { title: "Course", price: "$195", duration: "90 minutes" }
    job = { title: "Trainer", summary: "Teach", department: "Training", apply_url: "/contact" }
    sections = [ { type: "service_cards", items: [ card ] }, { type: "jobs_list", items: [ job ] } ]
    expect(described_class.validate_sections(sections, page_key: "courses")).to be_empty
    card.merge!(price: "x" * 61, duration: "<b>short</b>")
    job.merge!(summary: "<script>alert(1)</script>", apply_url: "javascript:alert(1)")
    expect(described_class.validate_sections(sections).size).to eq(4)
    job[:apply_url] = "data:text/plain,apply"
    expect(described_class.validate_sections(sections).join).to include("apply_url")
  end

  it "requires bounded galleries, accessible embeds and posters for loops" do
    photo = { "media_asset_id" => 1, "alt" => "Sample" }
    gallery = { "type" => "photo_gallery", "items" => [ photo ] }
    embed = { "type" => "video_embed", "video_url" => "https://vimeo.com/123", "title" => "Sample" }
    hero = { "type" => "hero", "heading" => "Sample", "media_asset_id" => 1, "video_media_asset_id" => 2 }
    expect(described_class.validate_sections([ gallery, embed, hero ])).to be_empty
    [ gallery.merge("items" => []), gallery.merge("items" => [ photo ] * 13), gallery.merge("items" => [ photo.except("alt") ]),
      gallery.merge("items" => [ photo.except("media_asset_id") ]), embed.merge("title" => "x"),
      embed.merge("video_url" => "https://example.test/123"), hero.except("media_asset_id") ].each do |invalid|
      expect(described_class.validate_sections([ invalid ])).not_to be_empty
    end
  end

  it "only normalizes direct YouTube and Vimeo URLs" do
    %w[youtube.com/watch?v= youtu.be/ www.youtube.com/embed/ youtube-nocookie.com/embed/].each do |prefix|
      expect(described_class.embed_url("https://#{prefix}abcDEF12_-3")).to eq("https://www.youtube-nocookie.com/embed/abcDEF12_-3?rel=0")
    end
    %w[vimeo.com/ player.vimeo.com/video/].each do |prefix|
      expect(described_class.embed_url("https://#{prefix}123")).to eq("https://player.vimeo.com/video/123?dnt=1")
    end
    %w[http://vimeo.com/1 https://vimeo.com/../1 https://youtu.be/123 https://vimeo.com/1?x=2 https://vimeo.com.evil/1 javascript:x data:x].each do |url|
      expect(described_class.embed_url(url)).to be_nil
    end
  end
end
