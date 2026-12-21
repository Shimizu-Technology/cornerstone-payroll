# frozen_string_literal: true

require "rails_helper"

RSpec.describe WebsitePageSchema do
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
end
