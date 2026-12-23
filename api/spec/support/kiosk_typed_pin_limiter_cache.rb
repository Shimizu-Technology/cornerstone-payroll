# frozen_string_literal: true

# The test Rails.cache is a NullStore, which can't count. Each example gets
# its own store for the kiosk PIN budgets, so counts never leak between them.
RSpec.configure do |config|
  config.before do
    Timekeeping::KioskTypedPinLimiter.cache = ActiveSupport::Cache::MemoryStore.new
  end

  config.after do
    Timekeeping::KioskTypedPinLimiter.cache = nil
  end
end
