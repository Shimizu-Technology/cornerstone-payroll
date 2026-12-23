# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261221150000_add_website_notification_settings")

RSpec.describe AddWebsiteNotificationSettings do
  it "reverses and reinstalls the non-null settings column" do
    connection = ActiveRecord::Base.connection
    ActiveRecord::Migration.suppress_messages do
      described_class.new.migrate(:down)
      expect(connection.column_exists?(:tenant_sites, :notification_settings)).to be(false)
      described_class.new.migrate(:up)
      expect(connection.column_exists?(:tenant_sites, :notification_settings, :jsonb, null: false, default: "{}")).to be(true)
    end
  end
end
