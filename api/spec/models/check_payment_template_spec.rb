# frozen_string_literal: true

require "rails_helper"

RSpec.describe CheckPaymentTemplate do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:payee) { CheckPayee.create!(company: company, name: "Treasurer of Guam", default_check_type: "grt") }

  def build_template(**attrs)
    described_class.new({ company: company, check_payee: payee, name: "GRT monthly", check_type: "grt",
      payment_period_type: "month", memo_pattern: "{Month} {Year} GRT" }.merge(attrs))
  end

  describe ".default_period" do
    it "defaults to last month, so January defaults to December of the prior year" do
      expect(described_class.default_period("month", today: Date.new(2027, 1, 5))).to eq(tax_year: 2026, tax_month: 12)
      expect(described_class.default_period("month", today: Date.new(2026, 12, 18))).to eq(tax_year: 2026, tax_month: 11)
      expect(described_class.default_period("month", today: Date.new(2026, 3, 31))).to eq(tax_year: 2026, tax_month: 2)
    end

    it "defaults quarterly and yearly templates to the last full quarter or year" do
      expect(described_class.default_period("quarter", today: Date.new(2027, 1, 5))).to eq(tax_year: 2026, tax_quarter: 4)
      expect(described_class.default_period("quarter", today: Date.new(2026, 5, 10))).to eq(tax_year: 2026, tax_quarter: 1)
      expect(described_class.default_period("year", today: Date.new(2027, 1, 5))).to eq(tax_year: 2026)
      expect(described_class.default_period("none", today: Date.new(2027, 1, 5))).to eq({})
    end

    it "uses the Guam-local date" do
      # 2026-12-31 20:00 UTC is already January 1 in Guam.
      travel_to(Time.utc(2026, 12, 31, 20)) do
        expect(described_class.default_period("month")).to eq(tax_year: 2026, tax_month: 12)
      end
    end
  end

  describe "#prefill" do
    let(:template) { build_template(default_description: "Gross receipts tax").tap(&:save!) }

    it "fills payee, type, period and the rendered memo, defaulting to last month" do
      expect(template.prefill(today: Date.new(2027, 1, 8))).to eq(
        check_payment_template_id: template.id, check_payee_id: payee.id, payable_to: "Treasurer of Guam", check_type: "grt",
        payment_period_type: "month", tax_year: 2026, tax_month: 12, tax_quarter: nil, memo: "December 2026 GRT",
        description: "Gross receipts tax", period_defaulted: true
      )
    end

    it "renders the memo for a chosen period" do
      expect(template.prefill(tax_year: "2026", tax_month: "11")).to include(tax_year: 2026, tax_month: 11, memo: "November 2026 GRT",
        period_defaulted: false)
    end

    it "refuses a period that doesn't fit the template" do
      expect { template.prefill(tax_year: 2026) }.to raise_error(ArgumentError, /month too/)
      expect { template.prefill(tax_year: 2026, tax_month: 13) }.to raise_error(ArgumentError, /Month must be/)
      expect { template.prefill(tax_year: 2026, tax_month: 11, tax_quarter: 4) }.to raise_error(ArgumentError, /takes no quarter/)
      expect { template.prefill(tax_year: "20x6", tax_month: 11) }.to raise_error(ArgumentError, /Year must be/)
    end

    it "refuses a deactivated template or payee" do
      template.update!(active: false, deactivated_at: Time.current)
      expect { template.prefill }.to raise_error(ArgumentError, /template is deactivated/)
      template.update!(active: true, deactivated_at: nil)
      payee.update_columns(active: false, deactivated_at: Time.current)
      expect { template.reload.prefill }.to raise_error(ArgumentError, /payee is deactivated/)
    end

    it "uses the payee's current name, so a rename shows up in new payments only" do
      template
      payee.update!(name: "Treasurer of Guam (DRT)")
      expect(template.reload.prefill(tax_year: 2026, tax_month: 11)).to include(payable_to: "Treasurer of Guam (DRT)")
    end
  end

  describe "validation" do
    it "accepts placeholders that fit the period kind" do
      expect(build_template).to be_valid
      expect(build_template(payment_period_type: "quarter", memo_pattern: "{Quarter} {Year} SWICA")).to be_valid
      expect(build_template(payment_period_type: "year", memo_pattern: "{Year} W-1")).to be_valid
      expect(build_template(payment_period_type: "none", memo_pattern: "Office rent")).to be_valid
    end

    it "refuses unknown placeholders, placeholders the period kind lacks and stray braces" do
      expect(build_template(memo_pattern: "{Monht} {Year}").tap(&:valid?).errors[:memo_pattern].join).to include("unknown placeholder {Monht}")
      expect(build_template(memo_pattern: "{Quarter} {Year}").tap(&:valid?).errors[:memo_pattern].join).to include("{Quarter}")
      expect(build_template(payment_period_type: "none", memo_pattern: "{Year}").tap(&:valid?).errors[:memo_pattern].join)
        .to include("no-period")
      expect(build_template(memo_pattern: "{Month} {Year").tap(&:valid?).errors[:memo_pattern].join).to include("unmatched brace")
    end

    it "refuses another company's payee, a deactivated payee and a duplicate name" do
      foreign = CheckPayee.create!(company: create(:company), name: "Treasurer of Guam")
      expect(build_template(check_payee: foreign).tap(&:valid?).errors[:check_payee].join).to include("this client's saved payees")

      build_template.save!
      expect(build_template(name: "grt  MONTHLY").tap(&:valid?).errors[:name].join).to include("already used")

      payee.reload.update!(active: false, deactivated_at: Time.current)
      expect(build_template(name: "Other").tap(&:valid?).errors[:check_payee].join).to include("deactivated")
      expect(build_template(name: "Other", active: false, deactivated_at: Time.current)).to be_valid
    end

    it "refuses the pay_period kind, which belongs to pay runs" do
      expect(build_template(payment_period_type: "pay_period", memo_pattern: nil)).not_to be_valid
    end
  end

  it "uses optimistic locking so a stale instance raises StaleObjectError" do
    template = build_template.tap(&:save!)
    first = described_class.find(template.id)
    second = described_class.find(template.id)

    first.update!(name: "GRT monthly v2")
    expect(first.lock_version).to eq(1)
    expect { second.update!(name: "Conflicting Template") }.to raise_error(ActiveRecord::StaleObjectError)
  end
end
