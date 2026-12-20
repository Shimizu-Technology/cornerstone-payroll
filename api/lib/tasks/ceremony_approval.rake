# frozen_string_literal: true

require_relative "../rls_task"

# Record the finalized electronic signing wording as an approved, immutable row.
# Both tasks only preview until CONFIRM is set, and print the target database
# first. See docs/runbooks/ELECTRONIC_FORM_SIGNING_ACTIVATION.md.
#
#   VERSION=2024-03-final-2026-12-20 bin/rails w9_ceremony:approve
#   VERSION=2024-03-final-2026-12-20 ACTOR="<who runs it>" CONFIRM=2024-03-final-2026-12-20 bin/rails w9_ceremony:approve
#
#   COMPANY_ID=1 KIND=self_service VERSION=self-service-2026-final-2026-12-20 bin/rails w4_ceremony:approve
#   ... ACTOR="<who runs it>" CONFIRM="<the company's exact name>" bin/rails w4_ceremony:approve
module CeremonyApprovalTask
  module_function

  def print_target
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    database = ActiveRecord::Base.connection.select_value("SELECT current_database()")
    host = config[:host].presence || ENV["PGHOST"].presence || "local socket"
    server = [ host, config[:port] || ENV["PGPORT"] ].compact.join(" ")
    puts "Database: #{database} on #{server} (#{Rails.env})"
  end

  def print_row(entry, attributes)
    puts "Wording: #{entry.version}"
    puts "SHA-256: #{entry.sha256} (matches the pinned finalized text)"
    puts "Source: #{entry.source}"
    puts "Approval reference: #{attributes.fetch(:approval_reference)}"
  end

  # True to write, false to preview. A wrong CONFIRM stops instead of previewing.
  def confirmed?(expected)
    given = ENV["CONFIRM"].to_s
    return false if given.empty?
    raise CeremonyApproval::Refused, "CONFIRM must be exactly: #{expected}" unless given == expected

    true
  end

  def actor
    name = ENV["ACTOR"].to_s.strip
    raise CeremonyApproval::Refused, "Set ACTOR to who is running this, for the audit log." if name.empty?

    AuditActor.operator(name)
  end

  def company_ids
    ENV["OPENS_FOR_COMPANY_IDS"].to_s.split(",").map { |id| Integer(id.strip, 10) }
  rescue ArgumentError
    raise CeremonyApproval::Refused, "OPENS_FOR_COMPANY_IDS must be company ids separated by commas."
  end

  def finish(result)
    row = result.ceremony
    puts result.status == :recorded ? "Recorded #{row.version} (row #{row.id})." : "Already recorded as row #{row.id}. Nothing was changed."
  end

  def guarded
    yield
  rescue KeyError => error
    abort "Missing #{error.key}."
  rescue CeremonyApproval::Refused, FinalizedSigningText::Unknown, FinalizedSigningText::PinMismatch => error
    abort "Refused: #{error.message}"
  end
end

namespace :w9_ceremony do
  desc "Preview or record the approved electronic Form W-9 wording for all companies (VERSION; ACTOR and CONFIRM=<version> to record)"
  RlsTask.system approve: :environment do
    CeremonyApprovalTask.guarded do
      approval = CeremonyApproval::W9.new(version: ENV.fetch("VERSION"), approval_reference: ENV["APPROVAL_REFERENCE"],
        in_house_position_reference: ENV["IN_HOUSE_POSITION_REFERENCE"])
      approval.require_form_certification!
      CeremonyApprovalTask.print_target
      CeremonyApprovalTask.print_row(approval.entry, approval.attributes)
      puts "Basis: in-house position (DRT not confirmed), #{approval.attributes.fetch(:in_house_position_reference)}"
      puts "Notice: #{approval.entry.program_notice}"
      puts "Wording in use now: #{W9CeremonyVersion.current&.version || 'none'}. Demo companies use the approved wording too."
      open = approval.open_real_companies
      puts "Real companies with Digital W-9 on: #{open.empty? ? 'none' : open.map { |company| "#{company.id} #{company.name}" }.join(', ')}"

      write = CeremonyApprovalTask.confirmed?(approval.entry.version)
      if write
        CeremonyApprovalTask.finish(approval.approve!(actor: CeremonyApprovalTask.actor, acknowledged_company_ids: CeremonyApprovalTask.company_ids))
        puts "Wording in use now: #{W9CeremonyVersion.current.version}."
      elsif (row = approval.existing)
        puts "Already recorded as row #{row.id}. Nothing to do."
      else
        puts "DRY RUN: nothing was written. Set ACTOR and CONFIRM=#{approval.entry.version} to record it."
      end
    end
  end
end

namespace :w4_ceremony do
  desc "Preview or record the approved electronic Form W-4 wording for one company (COMPANY_ID, KIND, VERSION; ACTOR and CONFIRM=<company name> to record)"
  RlsTask.system approve: :environment do
    CeremonyApprovalTask.guarded do
      company = Company.find_by(id: ENV.fetch("COMPANY_ID")) || raise(CeremonyApproval::Refused, "No company has that COMPANY_ID.")
      approval = CeremonyApproval::W4.new(company: company, kind: ENV.fetch("KIND"), version: ENV.fetch("VERSION"),
        approval_reference: ENV["APPROVAL_REFERENCE"])
      approval.require_offered_edition! unless approval.existing
      CeremonyApprovalTask.print_target
      puts "Company: #{company.id} #{company.name}"
      puts "Signing mode: #{approval.entry.kind}"
      CeremonyApprovalTask.print_row(approval.entry, approval.attributes)
      puts "Text:\n#{approval.entry.text}"

      if CeremonyApprovalTask.confirmed?(company.name)
        CeremonyApprovalTask.finish(approval.approve!(actor: CeremonyApprovalTask.actor))
      elsif (row = approval.existing)
        puts "Already recorded as row #{row.id}. Nothing to do."
      else
        puts "DRY RUN: nothing was written. Set ACTOR and CONFIRM to the company's exact name to record it."
      end
      puts "Go-live checks on this service:"
      W4GoLiveGates.for(company).checks_for(approval.entry.kind.to_sym).each { |check| puts "  #{check.status}: #{check.name}. #{check.detail}" }
    end
  end
end
