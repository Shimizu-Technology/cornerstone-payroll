# frozen_string_literal: true

require "json"
require_relative "../rls_task"

namespace :release_notes do
  desc "Idempotently import release note drafts from FILE, JSON, or STDIN (optional ORG_ID, PUBLISH_STAFF=true)"
  RlsTask.system draft: :environment do
    raw_json = if ENV["FILE"].present?
      File.read(ENV.fetch("FILE"))
    elsif ENV["JSON"].present?
      ENV.fetch("JSON")
    elsif !$stdin.tty?
      $stdin.read
    end

    abort("Provide release notes JSON via FILE=/path.json, JSON='[...]', or STDIN") if raw_json.blank?

    parsed = JSON.parse(raw_json)
    publish_staff = ActiveModel::Type::Boolean.new.cast(ENV["PUBLISH_STAFF"]) == true
    organizations = resolve_release_notes_organizations
    actor = AuditActor.system_job("release_notes:draft")

    total_created = 0
    total_skipped = 0

    organizations.each do |org|
      result = ReleaseNotes::DraftImporter.new(
        organization: org,
        actor: actor,
        publish_staff: publish_staff
      ).import!(parsed)
      total_created += result.created.size
      total_skipped += result.skipped.size
      puts "[release_notes:draft] org=#{org.id} created=#{result.created.size} skipped=#{result.skipped.size}"
    end

    puts "[release_notes:draft] done organizations=#{organizations.size} created=#{total_created} skipped=#{total_skipped}"
  rescue JSON::ParserError => e
    abort("Invalid JSON: #{e.message}")
  rescue ReleaseNotes::DraftImporter::InvalidInput, ReleaseNotes::DraftImporter::ConflictError, ActiveRecord::RecordInvalid => e
    abort("Could not import release notes: #{e.message}")
  end

  desc "Idempotently backfill Earlier changes (Sep–Dec 2026) summary entries for firm staff (optional ORG_ID)"
  RlsTask.system backfill_earlier_changes: :environment do
    organizations = resolve_release_notes_organizations
    actor = AuditActor.system_job("release_notes:backfill_earlier_changes")

    total_created = 0
    total_skipped = 0

    organizations.each do |org|
      result = ReleaseNotes::EarlierChangesBackfill.run!(organization: org, actor: actor)
      total_created += result.created.size
      total_skipped += result.skipped.size
      puts "[release_notes:backfill_earlier_changes] org=#{org.id} created=#{result.created.size} skipped=#{result.skipped.size}"
    end

    puts "[release_notes:backfill_earlier_changes] done organizations=#{organizations.size} created=#{total_created} skipped=#{total_skipped}"
  end
end

def resolve_release_notes_organizations
  if ENV["ORG_ID"].present?
    raw = ENV["ORG_ID"].to_s.strip
    unless raw.match?(/\A[1-9]\d{0,18}\z/) && raw.to_i <= (2**63 - 1)
      abort("Invalid ORG_ID '#{ENV['ORG_ID']}': must be a positive integer")
    end

    org = Organization.find_by(id: raw.to_i)
    abort("Organization #{raw} not found") unless org
    [ org ]
  else
    orgs = Organization.active.order(:id).to_a
    abort("No active organizations found") if orgs.empty?
    orgs
  end
end
