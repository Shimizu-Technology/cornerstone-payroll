# frozen_string_literal: true

# External workforce history snapshots (p3.12, #885). See
# docs/EXTERNAL_WORKFORCE_HISTORY_SNAPSHOT.md for the bundle contract.
module WorkforceHistoryTask
  module_function

  def company!
    abort "Set COMPANY_ID" if ENV["COMPANY_ID"].blank?

    company = TenantScope.as_system(reason: "Resolve company for workforce history task") { Company.find_by(id: ENV["COMPANY_ID"]) }
    abort "Company #{ENV['COMPANY_ID']} not found" unless company
    if ENV["EXPECTED_COMPANY_NAME"].present? && ENV["EXPECTED_COMPANY_NAME"] != company.name
      abort "Company #{company.id} is #{company.name.inspect}, not #{ENV['EXPECTED_COMPANY_NAME'].inspect}"
    end
    company
  end

  # The operator named in ACTOR_USER_ID must hold the same access the admin
  # page requires, checked again inside every write transaction.
  def authorizer
    abort "Set ACTOR_USER_ID" if ENV["ACTOR_USER_ID"].blank?

    actor_id = ENV.fetch("ACTOR_USER_ID")
    lambda do |locked_company|
      actor = User.lock.find_by(id: actor_id)
      unless actor && StaffRolePolicy.allowed?(actor, :manage_external_workforce_history) &&
          actor.payroll_access_allowed? && actor.can_access_company?(locked_company.id)
        raise ExternalWorkforceHistory::Error.new("actor_unauthorized",
          "ACTOR_USER_ID must be an active firm admin with access to this company.", status: :forbidden)
      end
      actor
    end
  end

  def run
    yield
  rescue ExternalWorkforceHistory::Error => error
    warn JSON.pretty_generate({ code: error.code, error: error.message }.merge(error.details))
    abort "FAILED: #{error.code}"
  rescue ModuleSwitch::Off
    abort "FAILED: workforce history is off for this company (a demo needs the phone clock on; a real company needs an active AIRE source, or the phone clock and cutoff notices on)."
  end
end

namespace :workforce_history do
  desc "Preview (default) or APPLY=true import an external workforce snapshot bundle: COMPANY_ID BUNDLE_DIR [ACTOR_USER_ID]"
  task import_snapshot: :environment do
    company = WorkforceHistoryTask.company!
    abort "Set BUNDLE_DIR to the bundle directory (manifest.json plus chunk files)" if ENV["BUNDLE_DIR"].blank?

    WorkforceHistoryTask.run do
      reader = ExternalWorkforceHistory::BundleReader.new(ENV.fetch("BUNDLE_DIR"))
      importer = ExternalWorkforceHistory::SnapshotImporter.new
      result = TenantScope.with_company(company.id) do
        if ENV["APPLY"] == "true"
          abort "FAILED: workforce history is off for this company." unless ExternalWorkforceHistory::Gate.enabled?(company)

          importer.import!(company: company, reader: reader, authorize: WorkforceHistoryTask.authorizer)
        else
          importer.preview(company: company, reader: reader)
        end
      end
      puts JSON.pretty_generate(result)
      puts("DRY RUN ONLY. Re-run with APPLY=true after the preview is reviewed.") unless result[:apply]
    end
  end

  desc "Verify a snapshot's stored bytes and checksums: COMPANY_ID SNAPSHOT_KEY [RECORD_TYPE SOURCE_ID] [APPLY=true ACTOR_USER_ID]"
  task verify_snapshot: :environment do
    company = WorkforceHistoryTask.company!
    abort "Set SNAPSHOT_KEY" if ENV["SNAPSHOT_KEY"].blank?

    WorkforceHistoryTask.run do
      TenantScope.with_company(company.id) do
        snapshot = ExternalWorkforceSnapshot.find_by(company_id: company.id, source_system: ENV.fetch("SOURCE_SYSTEM", "aire"),
          snapshot_key: ENV.fetch("SNAPSHOT_KEY"))
        abort "Snapshot #{ENV['SNAPSHOT_KEY']} not found for company #{company.id}" unless snapshot

        verifier = ExternalWorkforceHistory::SnapshotVerifier.new
        if ENV["RECORD_TYPE"].present? || ENV["SOURCE_ID"].present?
          record = snapshot.records.find_by(record_type: ENV["RECORD_TYPE"].to_s, source_id: ENV["SOURCE_ID"].to_s)
          abort "Record #{ENV['RECORD_TYPE']} #{ENV['SOURCE_ID']} is not in snapshot #{snapshot.snapshot_key}" unless record

          puts JSON.pretty_generate(verifier.verify_record(record).merge(canonical_payload: record.canonical_payload))
          abort "FAILED: stored bytes do not match the recorded checksum" unless record.checksum_verified?
          next
        end

        result = if ENV["APPLY"] == "true"
          abort "FAILED: workforce history is off for this company." unless ExternalWorkforceHistory::Gate.enabled?(company)

          verifier.verify!(company: company, snapshot_id: snapshot.id, authorize: WorkforceHistoryTask.authorizer)
        else
          verifier.check(snapshot)
        end
        puts JSON.pretty_generate(result)
        abort "FAILED: snapshot did not verify" unless result[:verified]
        puts("CHECK ONLY. Re-run with APPLY=true and ACTOR_USER_ID to mark the snapshot verified.") unless ENV["APPLY"] == "true"
      end
    end
  end

  desc "Preview (default) or APPLY=true convert historical statements and payroll obligations: COMPANY_ID SNAPSHOT_KEY [ACTOR_USER_ID]"
  task convert_statements_obligations: :environment do
    company = WorkforceHistoryTask.company!
    abort "Set SNAPSHOT_KEY" if ENV["SNAPSHOT_KEY"].blank?

    WorkforceHistoryTask.run do
      TenantScope.with_company(company.id) do
        abort "FAILED: the phone clock is not on for this company." unless ExternalWorkforceHistory::Gate.enabled?(company)

        snapshot = ExternalWorkforceSnapshot.find_by(
          company_id: company.id,
          source_system: ENV.fetch("SOURCE_SYSTEM", "aire"),
          snapshot_key: ENV.fetch("SNAPSHOT_KEY")
        )
        abort "Snapshot #{ENV['SNAPSHOT_KEY']} not found for company #{company.id}" unless snapshot

        converter = ExternalWorkforceHistory::StatementObligationConverter.new
        result = if ENV["APPLY"] == "true"
          converter.convert!(company: company, snapshot_id: snapshot.id, authorize: WorkforceHistoryTask.authorizer)
        else
          converter.preview(company: company, snapshot_id: snapshot.id)
        end
        puts JSON.pretty_generate(result)
        puts("DRY RUN ONLY. Re-run with APPLY=true and ACTOR_USER_ID after reviewing the preview.") unless result[:apply]
      end
    end
  end

  desc "Preview (default) or APPLY=true convert a snapshot into native time, schedules and leave: COMPANY_ID SNAPSHOT_KEY [ACTOR_USER_ID] [LIMIT]"
  task convert_snapshot: :environment do
    company = WorkforceHistoryTask.company!
    abort "Set SNAPSHOT_KEY" if ENV["SNAPSHOT_KEY"].blank?

    WorkforceHistoryTask.run do
      TenantScope.with_company(company.id) do
        snapshot = ExternalWorkforceSnapshot.find_by(company_id: company.id, source_system: ENV.fetch("SOURCE_SYSTEM", "aire"),
          snapshot_key: ENV.fetch("SNAPSHOT_KEY"))
        abort "Snapshot #{ENV['SNAPSHOT_KEY']} not found for company #{company.id}" unless snapshot

        if ENV["APPLY"] == "true"
          abort "FAILED: the phone clock is not on for this company." unless ExternalWorkforceHistory::Gate.enabled?(company)

          puts JSON.pretty_generate(ExternalWorkforceHistory::Conversion::Runner.new.convert!(
            company: company, snapshot_id: snapshot.id, limit: ENV["LIMIT"], authorize: WorkforceHistoryTask.authorizer
          ))
        else
          puts JSON.pretty_generate(ExternalWorkforceHistory::Conversion::Reconciliation.new.report(company: company, snapshot_id: snapshot.id))
          puts("PREVIEW ONLY (nothing converted). Re-run with APPLY=true and ACTOR_USER_ID to convert; repeat it to resume after a stop.")
        end
      end
    end
  end

  desc "Print the source-vs-target reconciliation for a snapshot: COMPANY_ID SNAPSHOT_KEY"
  task reconcile_snapshot: :environment do
    company = WorkforceHistoryTask.company!
    abort "Set SNAPSHOT_KEY" if ENV["SNAPSHOT_KEY"].blank?

    WorkforceHistoryTask.run do
      TenantScope.with_company(company.id) do
        snapshot = ExternalWorkforceSnapshot.find_by(company_id: company.id, source_system: ENV.fetch("SOURCE_SYSTEM", "aire"),
          snapshot_key: ENV.fetch("SNAPSHOT_KEY"))
        abort "Snapshot #{ENV['SNAPSHOT_KEY']} not found for company #{company.id}" unless snapshot

        report = ExternalWorkforceHistory::Conversion::Reconciliation.new.report(company: company, snapshot_id: snapshot.id)
        puts JSON.pretty_generate(report)
        abort "NOT RECONCILED: see differences" unless report[:reconciled]
      end
    end
  end
end
