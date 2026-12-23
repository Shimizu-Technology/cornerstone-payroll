class AddWebsiteNotificationSettings < ActiveRecord::Migration[8.1]
  def change
    add_column :tenant_sites, :notification_settings, :jsonb, default: {}, null: false
  end
end
