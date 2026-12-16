# frozen_string_literal: true

# Owner maintenance (acceptance.sh): the normalized fixture digest the reset
# test compares across homes. Every table in public except Solid Queue,
# Cache and Cable and Rails' own bookkeeping, with what differs between two
# builds of the same data removed: ids and foreign keys, timestamps, generated
# tokens, keys, digests, checksums and fingerprints (the seeded QuickBooks
# sample files embed their build time; PIN verifiers are salted), and
# encrypted ciphertext (read back as plaintext instead). Rows are sorted by their normalized content, which is their
# natural key once ids are gone. ARGV[0] is where the normalized rows go, for
# a diff; prints FIXTURE_DIGEST and one TABLE line per table.
require "digest"

SKIP_TABLES = /\A(schema_migrations|ar_internal_metadata|solid_(queue|cache|cable)_.*)\z/
DROP_COLUMN = /\A(id|.*_id|.*_ids|.*_at|.*_token|.*token_digest|.*_digest|.*_key|.*_secret|.*_nonce|.*_salt|.*_fingerprint|.*_hash|
  key|checksum|.*_checksum|sha256|.*_sha256|fingerprint|verifier|.*_verifier|signature|request_id|ip_address|user_agent|
  session_.*|.*_session_id|sid|jti|version_token|lock_version)\z/x
TIMESTAMP = /\A\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}/

def normalize(value)
  case value
  when Hash then value.reject { |key, _| key.to_s.match?(DROP_COLUMN) }.sort.to_h.transform_values { |inner| normalize(inner) }
  when Array then value.map { |inner| normalize(inner) }
  when Time, DateTime, ActiveSupport::TimeWithZone then "<time>"
  when String then value.match?(TIMESTAMP) ? "<time>" : value
  when BigDecimal then value.to_s("F")
  else value
  end
end

out = ARGV.fetch(0)
Rails.application.eager_load!
connection = ActiveRecord::Base.connection
models = ActiveRecord::Base.descendants.reject(&:abstract_class?).select(&:table_exists?).group_by(&:table_name)
dump = {}
TenantScope.as_system(reason: "Compute the local mirror's normalized fixture digest") do
  tables = connection.select_values("SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename").grep_v(SKIP_TABLES)
  tables.each do |table|
    model = models[table]&.min_by { |candidate| candidate.ancestors.size }
    encrypted = Array(model.try(:encrypted_attributes)).map(&:to_s)
    columns = connection.columns(table).reject { |column| column.name.match?(DROP_COLUMN) || %i[datetime uuid].include?(column.type) }
    select = columns.map { |column| connection.quote_column_name(column.name) }.join(", ").presence || "1"
    # Ciphertext differs per home; the plaintext must not.
    rows = if encrypted.any?
             model.unscoped.find_each.map { |record| columns.to_h { |column| [ column.name, record.read_attribute(column.name) ] } }
           else
             connection.select_all("SELECT #{select} FROM #{connection.quote_table_name(table)}").to_a.map do |row|
               columns.to_h { |column| [ column.name, %i[json jsonb].include?(column.type) && row[column.name] ? JSON.parse(row[column.name]) : row[column.name] ] }
             end
           end
    dump[table] = rows.map { |row| JSON.generate(normalize(row)) }.sort
  end
end
File.write(out, JSON.generate(dump))
File.chmod(0o600, out)
digests = dump.transform_values { |rows| Digest::SHA256.hexdigest(rows.join("\n")) }
digests.each { |table, digest| puts "TABLE #{table} rows=#{dump[table].size} sha256=#{digest}" }
puts "FIXTURE_DIGEST #{Digest::SHA256.hexdigest(digests.map { |table, digest| "#{table}:#{digest}" }.join("\n"))}"
