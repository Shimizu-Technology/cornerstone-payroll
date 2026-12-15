# frozen_string_literal: true

# One seed-compatibility run, in its own Rails process and disposable database
# (spec/db/seed_compatibility_spec.rb): load db/schema.rb into the empty
# database, run the seed twice, and write normalized snapshots as JSON.
#
#   bin/rails runner spec/fixtures/seed_compat/child.rb SEED_FILE OUTPUT.json
#
# SEED_FILE is the pinned pre-extraction db/seeds.rb or the current one.
require_relative "isolation"

seed_file, output = ARGV.fetch(0), ARGV.fetch(1)
isolation = SeedCompatIsolation.verify!

connection = ActiveRecord::Base.connection
abort "seed compatibility: #{connection.current_database} is not a disposable seedcompat database" unless
  connection.current_database.match?(/\Acornerstone_payroll_seedcompat_\d+_(old|new|trace)\z/)
abort "seed compatibility: #{connection.current_database} is not empty" if connection.tables.any?

# Production's cache, queue and cable databases fall back to DATABASE_URL, so
# a fresh production db:prepare loads all four schemas into one database.
ActiveRecord::Schema.verbose = false
%w[schema cache_schema queue_schema cable_schema].each { |name| load Rails.root.join("db/#{name}.rb") }
ActiveRecord::Base.connection.schema_cache.clear!
ActiveRecord::Base.descendants.each(&:reset_column_information)

TIME_TYPES = %i[datetime timestamp timestamptz time].freeze

def normalize(model, record, foreign_keys)
  model.columns.each_with_object({}) do |column, row|
    name = column.name
    next if name == "id" || name == "created_at" || name == "updated_at"

    value = record[name]
    row[name] =
      if foreign_keys.key?(name) then foreign_keys.fetch(name).call(value)
      elsif name.end_with?("_id") then value.nil? ? nil : "<id>"
      elsif TIME_TYPES.include?(column.type) then value.nil? ? nil : "<time>"
      elsif value.is_a?(BigDecimal) then value.to_s("F")
      elsif value.is_a?(Date) then value.iso8601
      else value
      end
  end
end

config_year = ->(id) { id && AnnualTaxConfig.find(id).tax_year }
filing_key = lambda do |id|
  next nil unless id

  config = FilingStatusConfig.find(id)
  [ config.annual_tax_config.tax_year, config.filing_status ]
end

# Business tables: natural key (for comparison) and foreign keys turned into
# their parent's natural key.
TABLES = {
  TaxTable => [ %w[tax_year filing_status pay_frequency], {} ],
  AnnualRetirementLimit => [ %w[tax_year], {} ],
  AnnualTaxConfig => [ %w[tax_year], {} ],
  FilingStatusConfig => [ %w[annual_tax_config_id filing_status], { "annual_tax_config_id" => config_year } ],
  TaxBracket => [ %w[filing_status_config_id bracket_order], { "filing_status_config_id" => filing_key } ],
  InformationReturnThreshold => [ %w[form_type tax_year], {} ],
  DeliveryDisclosure => [ %w[kind version], {} ],
  CertifiedPayrollRuleSet => [ %w[regime_key version], {} ],
  GuamCcpwrSchedule => [ %w[occupation_key version], {} ],
  PayComponentTaxRule => [ %w[company_id component_key version], {} ]
}.freeze

def snapshot(tables)
  TenantScope.as_system(reason: "Seed compatibility snapshot") do
    tables.to_h do |model, (key, foreign_keys)|
      rows = model.unscoped.order(:id).map { |record| normalize(model, record, foreign_keys) }
      [ model.name, { "insertion_order" => rows.map { |row| row.values_at(*key) },
                      "rows" => rows.sort_by { |row| row.values_at(*key).to_json } } ]
    end
  end
end

# Audit values with ids and times replaced, so two databases compare equal
# only when their audit content does.
def normalize_audit_value(key, value)
  case value
  when Hash then value.to_h { |name, item| [ name.to_s, normalize_audit_value(name.to_s, item) ] }.sort.to_h
  when Array then value.map { |item| normalize_audit_value(key, item) }
  else
    if key.to_s == "id" || key.to_s.end_with?("_id", "_ids") then value.nil? ? nil : "<id>"
    elsif key.to_s.end_with?("_at", "_on") || value.to_s.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/) then value.nil? ? nil : "<time>"
    else value
    end
  end
end

# The audited record's natural key, for the business tables above.
def audited_key(record_type, record_id)
  model = TABLES.keys.find { |candidate| candidate.name == record_type }
  return [ record_type, record_id.nil? ? nil : "<id>" ] unless model && record_id

  key, foreign_keys = TABLES.fetch(model)
  record = model.unscoped.find_by(id: record_id)
  [ record_type, record && normalize(model, record, foreign_keys).values_at(*key) ]
end

def audit_rows
  TenantScope.as_system(reason: "Seed compatibility audit snapshot") do
    {
      "TaxConfigAuditLog" => TaxConfigAuditLog.unscoped.order(:id).map do |log|
        { "action" => log.action, "auditable" => [ "AnnualTaxConfig", log.annual_tax_config&.tax_year ],
          "field_name" => log.field_name, "old_value" => log.old_value, "new_value" => log.new_value, "ip_address" => log.ip_address&.to_s }
      end,
      "AuditLog" => AuditLog.unscoped.order(:id).map do |log|
        { "action" => log.action, "auditable" => audited_key(log.record_type, log.record_id), "event_category" => log.event_category,
          "subject_name" => log.subject_name, "actor_type" => log.actor_type, "metadata" => normalize_audit_value("metadata", log.metadata.to_h) }
      end
    }
  end
end

# As db:seed runs it (Rails.application.load_seed): inside the load_seed
# callbacks, which run Active Job inline.
def run_seed(file)
  Rails.application.run_callbacks(:load_seed) { load file }
end

results = { "database" => connection.current_database, "rails_env" => Rails.env, "deployment_env" => ENV["DEPLOYMENT_ENV"],
            "isolation" => isolation }
# Proves the outbound guard is active in this process: its one log line.
results["guard_probe"] =
  begin
    Addrinfo.getaddrinfo("seedcompat-guard-probe.invalid", 443)
    "not refused"
  rescue IOError
    "refused"
  end
run_seed(seed_file)
results["first"] = snapshot(TABLES)
results["audit_after_first"] = audit_rows
run_seed(seed_file)
results["second"] = snapshot(TABLES)
results["audit_after_second"] = audit_rows
File.write(output, JSON.pretty_generate(results))
