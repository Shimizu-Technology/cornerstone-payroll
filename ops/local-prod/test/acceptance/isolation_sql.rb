# frozen_string_literal: true

# Runs as payroll_app (staff.env, guard raise; acceptance.sh): counts the
# known Catering and Kitchen rows (ARGV[0], known_ids.rb's JSON) through RLS,
# in each tenant's own context and in the other's. Prints one ISOLATION_SQL
# JSON line; the caller decides pass or fail.
ids = JSON.parse(ARGV.fetch(0))
TABLES = {
  "employees" => "employee_id", "pay_periods" => "pay_period_id", "payroll_items" => "payroll_item_id",
  "client_documents" => "document_id", "timekeeping_punches" => "punch_ids", "punch_entries" => "punch_entry_id",
  "timecards" => "timecard_id"
}.freeze
connection = ActiveRecord::Base.connection
role = connection.select_one("SELECT current_user AS role, (SELECT rolbypassrls FROM pg_roles WHERE rolname = current_user) AS bypass")
count = lambda do |context_company, owner_key|
  TenantScope.with_company(context_company) do
    TABLES.to_h do |table, key|
      wanted = Array(ids.fetch(owner_key).fetch(key)).map { |id| Integer(id) }
      [ table, connection.select_value("SELECT count(*) FROM #{table} WHERE id IN (#{wanted.join(',')})").to_i ]
    end
  end
end
kitchen, catering = ids.fetch("harbor-finch-kitchen"), ids.fetch("harbor-finch-catering")
result = {
  role: role["role"], bypassrls: role["bypass"], guard_mode: RlsConfiguration.mode,
  catering_in_catering: count.call(catering.fetch("company_id"), "harbor-finch-catering"),
  kitchen_in_kitchen: count.call(kitchen.fetch("company_id"), "harbor-finch-kitchen"),
  catering_in_kitchen: count.call(kitchen.fetch("company_id"), "harbor-finch-catering"),
  kitchen_in_catering: count.call(catering.fetch("company_id"), "harbor-finch-kitchen")
}
puts "ISOLATION_SQL #{JSON.generate(result)}"
