# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261221120000_extend_website_pages")

RSpec.describe ExtendWebsitePages do
  it "refuses rollback without dropping custom data, columns or the slot index" do
    connection = ActiveRecord::Base.connection
    organization = create(:organization)
    TenantScope.with_website_org(organization.id) do
      site = TenantSite.create!(organization: organization, site_host_label: "harbor-finch", template_key: "employer_business")
      page = site.pages.create!(page_key: "courses", slug: "courses", title: "Courses")
      expect do
        connection.transaction(requires_new: true) do
          ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /website_core_only/) { |error| expect(error.cause).to be_a(PG::CheckViolation) }
      expect(connection.column_exists?(:tenant_site_pages, :page_slot)).to be(true)
      expect(connection.column_exists?(:tenant_site_pages, :show_in_nav)).to be(true)
      expect(connection.indexes(:tenant_site_pages).map(&:name)).to include("idx_tenant_site_pages_slot")
      expect(page.reload.slug).to eq("courses")
    end
  end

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
