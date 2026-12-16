# frozen_string_literal: true

# Owner maintenance (acceptance.sh reset): what an audit session can leave
# behind, before audit.sh reset. ARGV[0] is known_ids.rb's JSON. Changes a pay
# period and an employee, stores one Active Storage file and one object through
# the local R2 service, renames a QA identity and adds an address to Kitchen's
# list. Prints AUDIT_EDITS with the keys reset must remove.
ids = JSON.parse(ARGV.fetch(0))
kitchen = ids.fetch("harbor-finch-kitchen")
tag = SecureRandom.hex(4)
result = TenantScope.with_company(kitchen.fetch("company_id")) do
  PayPeriod.find(kitchen.fetch("pay_period_id")).update_columns(notes: "audit edit #{tag}")
  Employee.find(kitchen.fetch("employee_id")).update_columns(address_line2: "Audit edit #{tag}")
  # The app keeps no Active Storage tables; files go through its configured
  # service (the local disk service under LOCAL_STORAGE_ROOT) by key.
  data = "audit upload #{tag}\n"
  storage_key = "audit-upload-#{tag}"
  ActiveStorage::Blob.service.upload(storage_key, StringIO.new(data), checksum: OpenSSL::Digest::MD5.base64digest(data))
  r2_key = "audit/#{tag}/audit-object.txt"
  R2StorageService.new.upload(r2_key, "audit object #{tag}\n", content_type: "text/plain")
  DemoEmailApproval.create!(company_id: kitchen.fetch("company_id"), email: "qa-audit-added-#{tag}+clerk_test@example.com", source: "admin_added")
  { ok: ActiveStorage::Blob.service.exist?(storage_key), tag: tag, storage_key: storage_key, r2_key: r2_key,
    storage_service: ActiveStorage::Blob.service.class.name }
end
TenantScope.as_system(reason: "Rename a QA identity for the local mirror's reset test") do
  User.find(ids.fetch("users").fetch("qa-manager")).update!(name: "QA Manager (audit edit #{tag})")
end
puts "AUDIT_EDITS #{JSON.generate(result)}"
