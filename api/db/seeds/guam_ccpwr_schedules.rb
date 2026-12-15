# frozen_string_literal: true

# Version 1 (effective 2026-08-24) of the Guam DOL Common Construction
# Prevailing Wage Rates schedule, for databases built from schema.rb
# (CreateGuamCcpwrSchedules inserts the same 14 rows on migrated databases).
# Adds only missing (occupation_key, version) rows.
require Rails.root.join("db/migrate/support/guam_ccpwr_schedule_seeds")

GuamCcpwrScheduleSeeds::ROWS.each do |row|
  GuamCcpwrSchedule.find_or_create_by!(
    occupation_key: row.fetch(:occupation_key),
    version: GuamCcpwrScheduleSeeds::VERSION
  ) do |schedule|
    schedule.occupation_name = row.fetch(:occupation_name)
    schedule.hourly_rate = BigDecimal(row.fetch(:hourly_rate))
    schedule.effective_from = GuamCcpwrScheduleSeeds::EFFECTIVE_FROM
    schedule.source_url = GuamCcpwrScheduleSeeds::SOURCE_URL
    schedule.source_document_date = GuamCcpwrScheduleSeeds::SOURCE_DOCUMENT_DATE
    schedule.source_sha256 = GuamCcpwrScheduleSeeds::SOURCE_SHA256
    schedule.source_reference = GuamCcpwrScheduleSeeds::SOURCE_REFERENCE
    schedule.approved_at = Time.current
  end
end
