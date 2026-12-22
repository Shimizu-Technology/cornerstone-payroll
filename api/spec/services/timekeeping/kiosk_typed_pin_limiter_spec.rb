# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::KioskTypedPinLimiter do
  let(:company) { create(:company) }
  let(:user) { create(:user, company: company, organization: company.organization) }

  def limiter(cache)
    described_class.new(user: user, company: company, endpoint: "assign_worker_pin", strict: false, cache: cache)
  end

  it "maps assign and reset modes to a budget, and none for Let them set it" do
    expect([ nil, "", " generate ", "custom", "worker_self_set", "bogus" ].map { |mode| described_class.kind_for_mode(mode) })
      .to eq([ "generate", "generate", "generate", "typed", nil, nil ])
  end

  it "fails closed in production when the counts would live in one process" do
    allow(Rails.env).to receive(:production?).and_return(true)
    [ ActiveSupport::Cache::MemoryStore.new, ActiveSupport::Cache::NullStore.new ].each do |cache|
      expect(limiter(cache).spend!("generate")).to eq(described_class::UNAVAILABLE)
    end
  end

  it "fails closed when the store can't count, and counts only allowed requests" do
    expect(limiter(ActiveSupport::Cache::NullStore.new).spend!("generate")).to eq(described_class::UNAVAILABLE)

    cache = ActiveSupport::Cache::MemoryStore.new
    stub_const("#{described_class}::GENERATE_NORMAL", {
      "user" => { "hour" => 1, "day" => 10 }, "company" => { "hour" => 10, "day" => 10 }
    })
    expect(limiter(cache).spend!("generate")).to be_nil
    3.times { expect(limiter(cache).spend!("generate")).to have_attributes(scope: "user", window: "hour", kind: "generate") }
    company_day = cache.increment("kiosk_typed_pins:generate:company:#{company.id}:day:#{Time.current.to_i / 86_400}", 0)
    expect(company_day).to eq(1)
  end
end
