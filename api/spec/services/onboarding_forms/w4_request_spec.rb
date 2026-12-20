# frozen_string_literal: true

require "rails_helper"

RSpec.describe OnboardingForms::W4Request do
  def request(exempt_deadline:, form_year: 2026)
    described_class.new(wording: "exempt_renewal", form_year: form_year, online_open: true, exempt_deadline: exempt_deadline)
  end

  it "names the renewal year's form in December, not the form offered today" do
    # A 2026 exempt claim ends after Feb 16, 2027 and is renewed on the 2027 form,
    # while the form offered in December 2026 is still the 2026 one.
    text = request(exempt_deadline: Date.new(2027, 2, 16)).paragraphs("Example Bakery").join(" ")
    expect(text).to include("complete a new 2027 Form W-4 claiming exempt by then")
    expect(text).not_to include("2026 Form W-4")
  end

  it "leaves the year out when that year's edition isn't registered" do
    text = request(exempt_deadline: Date.new(2029, 2, 15), form_year: 2027).paragraphs("Example Bakery").join(" ")
    expect(text).to include("complete a new Form W-4 claiming exempt by then")
    expect(text).not_to match(/20\d\d Form W-4/)
  end

  it "tells an exempt worker what 31.3402(f)(4)-1(b) does after the deadline, never that withholding stays the same" do
    renewal = request(exempt_deadline: Date.new(2027, 2, 16))
    text = renewal.paragraphs("Example Bakery").join(" ")
    expect(text).to include("ends after February 16, 2027")
    expect(text).to include("must withhold federal income tax as if you were single (or married filing separately)")
    expect([ text, renewal.preheader ].join(" ")).not_to include("stays the same")
  end
end
