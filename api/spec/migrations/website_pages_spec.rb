# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261221120000_extend_website_pages")

RSpec.describe ExtendWebsitePages do
  it "round trips the core-only constraint and the bounded unique slot index" do
    connection = ActiveRecord::Base.connection
    connection.transaction(requires_new: true) do
      migration = described_class.new
      ActiveRecord::Migration.suppress_messages do
        migration.migrate(:down)
        expect(connection.column_exists?(:tenant_site_pages, :page_slot)).to be(false)
        migration.migrate(:up)
        migration.migrate(:down)
        migration.migrate(:up)
      end
      expect(connection.indexes(:tenant_site_pages).find { |i| i.name == "idx_tenant_site_pages_slot" }.unique).to be(true)
      expect(connection.column_exists?(:tenant_site_pages, :show_in_nav)).to be(true)
      raise ActiveRecord::Rollback
    end
  end
end
