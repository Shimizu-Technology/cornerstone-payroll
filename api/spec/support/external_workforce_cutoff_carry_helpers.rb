# frozen_string_literal: true

# AIRE-shaped payroll calendar period, revision and cutoff acknowledgment rows
# for the cutoff carry (p3.15, #888), plus a shared context that builds the
# Payroll side: a demo company with the phone clock and cutoff controls on, one
# open pay period AIRE knows by its dates, a manager
# and a kiosk worker, and AIRE users matched to them.
module ExternalWorkforceCutoffCarryHelpers
  POLICY_CUTOFF = "2026-12-17T17:00:00+10:00"

  def aire_policy_cutoff
    POLICY_CUTOFF
  end

  # publication names the revision (by id) the period row currently points at,
  # and lock_version is AIRE's counter that an acknowledgment of that
  # publication has to carry. Both are left off unless given.
  def aire_calendar_period(id, start_date: "2026-12-01", end_date: "2026-12-15", pay_date: "2026-12-20", publication: nil, lock_version: nil)
    period = { "id" => id, "start_date" => start_date, "end_date" => end_date, "pay_date" => pay_date,
               "created_at" => "2026-11-20T08:00:00.000Z" }
    period["publication_id"] = aire_publication_id(publication) if publication
    period["lock_version"] = lock_version unless lock_version.nil?
    period
  end

  # A deterministic UUID, so a publication or override can be named by a number.
  def aire_uuid(seed)
    hex = Digest::SHA256.hexdigest(seed.to_s)
    "#{hex[0, 8]}-#{hex[8, 4]}-4#{hex[13, 3]}-a#{hex[17, 3]}-#{hex[20, 12]}"
  end

  def aire_publication_id(revision_id)
    aire_uuid("publication:#{revision_id}")
  end

  # The cutoff_override object AIRE stamps on an override publication
  # (aire_cutoff_override_publication.json). A republish of the same override
  # carries the same override_id.
  def aire_override(action:, previous:, set_at:, reason: "Holiday week", name: "Chels", system: "cornerstone_payroll",
                    role: "org_admin", override_id: aire_uuid("override:#{set_at}"))
    { "override_id" => override_id, "action" => action, "reason" => reason, "set_at" => set_at,
      "set_by" => { "name" => name, "system" => system, "role" => role }, "previous_cutoff_at" => previous }
  end

  # One payroll_calendar_period_revisions row. The publication's own columns
  # (period, schedule version, publication id, published_at) sit on the row;
  # its body, including the cutoff fields, sits in the jsonb payload column.
  def aire_calendar_revision(id, period_id:, version:, cutoff_at:, policy_cutoff_at: POLICY_CUTOFF, override: nil, published_at: nil)
    publication_id = aire_publication_id(id)
    published_at ||= override ? override["set_at"] : "2026-11-20T08:00:00.000Z"
    body = {
      "schema_version" => "2.0", "start_date" => "2026-12-01", "end_date" => "2026-12-15", "pay_date" => "2026-12-20",
      "cutoff_at" => cutoff_at, "time_zone" => "Pacific/Guam", "cutoff_source" => override ? "override" : "policy",
      "lock_mode" => "scheduled", "cutoff_rule" => "before_pay_date", "cutoff_days" => 3,
      "schedule_version" => version, "publication_id" => publication_id
    }
    body = body.merge("policy_cutoff_at" => policy_cutoff_at, "cutoff_override" => override) if override
    { "id" => id, "payroll_calendar_period_id" => period_id, "schedule_version" => version, "publication_id" => publication_id,
      "request_checksum" => Digest::SHA256.hexdigest("revision:#{id}"), "payload" => body, "published_at" => published_at,
      "created_at" => published_at, "updated_at" => published_at }
  end

  # One payroll_cutoff_acknowledgements row: who acknowledged which
  # publication at which stage. There is no surface and no cutoff time; the
  # row's created_at is when it was acknowledged. publication names the
  # revision (by id) that was acknowledged.
  def aire_cutoff_ack(id, period_id:, user_id:, publication:, stage:, created_at:, publication_version: 1)
    { "id" => id, "user_id" => user_id, "payroll_calendar_period_id" => period_id, "publication_id" => aire_publication_id(publication),
      "publication_version" => publication_version, "stage" => stage, "created_at" => created_at, "updated_at" => created_at }
  end

  # Writes a bundle, imports it and verifies it. Returns the snapshot id.
  def import_verified_snapshot!(records, key:, company:, actor:, verify: true)
    dir = Dir.mktmpdir("cutoff-carry-bundle")
    write_bundle(dir, records: records, snapshot_key: key, chunk_size: 50)
    authorize = ->(_locked) { actor }
    snapshot_id = TenantScope.with_company(company.id) do
      result = ExternalWorkforceHistory::SnapshotImporter.new.import!(
        company: company, reader: ExternalWorkforceHistory::BundleReader.new(dir), authorize: authorize
      )
      if verify
        ExternalWorkforceHistory::SnapshotVerifier.new.verify!(company: company, snapshot_id: result[:snapshot_id], authorize: authorize)
      end
      result[:snapshot_id]
    end
    snapshot_id
  ensure
    FileUtils.remove_entry(dir) if dir && File.directory?(dir)
  end
end

# The Payroll side of every p3.15 spec. "now" is 12:30 AM Guam on Dec 17:
# the active notice is in its 24h stage and AIRE's last cutoff (9 PM that
# day) is still ahead.
RSpec.shared_context "cutoff carry fixture" do
  include ExternalWorkforceHistoryHelpers
  include ExternalWorkforceCutoffCarryHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) { aire_demo_company(name: "Harbor Finch Cutoff Carry", organization: organization) }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Chels Admin", clerk_id: "user_carry_owner") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, name: "Marge Manager", clerk_id: "user_carry_manager") }
  let!(:manager_employee) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company, department: nil, first_name: "Marge", last_name: "Manager") }
  end
  let!(:worker) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  end
  let!(:pay_period) do
    TenantScope.as_system(reason: "Fixture") do
      create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20))
    end
  end
  let(:policy_cutoff) { guam.local(2026, 12, 17, 17) }

  around do |example|
    travel_to(guam.local(2026, 12, 17, 0, 30)) { example.run }
  end

  before do
    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company, confirmed_by: org_admin, time_tracking_cutoff_days: 3)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::PARENT_KEY, actor: org_admin, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: nil)
      set_time_cutoff_mode!(company, "remind")
      CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)
    end
  end

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  def mapper
    ExternalWorkforceHistory::IdentityMapper.new
  end

  # Matches AIRE worker 11 to the kiosk worker and AIRE worker 12 to the
  # manager, with the manager's Payroll sign-in verified.
  def match_workers!(snapshot_id: nil)
    in_company do
      authorize = ->(_locked) { org_admin }
      EmployeeAccountLink.create!(user: manager, company: company, employee: manager_employee, status: "active")
      { "11" => worker, "12" => manager_employee }.each do |source_id, employee|
        mapping = ExternalWorkforceIdentityMapping.find_by!(source_worker_id: source_id)
        mapper.record_disposition!(company: company, mapping_id: mapping.id, disposition: "matched", employee_id: employee.id,
          reason: "Same person", lock_version: mapping.lock_version, authorize: authorize)
      end
      mapping = ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "12")
      mapper.record_login_link!(company: company, mapping_id: mapping.id, status: "verified", note: "Confirmed", lock_version: mapping.lock_version,
        authorize: authorize)
    end
  end

  def carry(snapshot_id, mode: :execute, actor: org_admin)
    in_company do
      ExternalWorkforceHistory::CutoffCarry.new(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { actor }).public_send(mode)
    end
  end

  # The cutoff history AIRE had for the pay period: a change to 8 PM on Dec 10
  # (made by Chels in Payroll), a second change to 9 PM on Dec 12 (made by an
  # AIRE owner with no Payroll user), and the acknowledgments recorded against
  # them. AIRE user 12 is a manager; with dual_role they also clock in.
  def aire_cutoff_records(extra: [], dual_role: false)
    [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      bundle_record("worker", aire_worker(12, first_name: "Marge", last_name: "Manager", role: "manager", kiosk: dual_role)),
      bundle_record("worker", aire_worker(13, first_name: "Ben", last_name: "Santos")),
      bundle_record("payroll_calendar_period", aire_calendar_period(301, publication: 402, lock_version: 1)),
      bundle_record("payroll_calendar_period_revision", aire_calendar_revision(401, period_id: 301, version: 2,
        cutoff_at: "2026-12-17T20:00:00+10:00",
        override: aire_override(action: "change", previous: aire_policy_cutoff, set_at: "2026-12-10T09:00:00+10:00"))),
      bundle_record("payroll_calendar_period_revision", aire_calendar_revision(402, period_id: 301, version: 3,
        cutoff_at: "2026-12-17T21:00:00+10:00",
        override: aire_override(action: "change", previous: "2026-12-17T20:00:00+10:00", set_at: "2026-12-12T15:30:00+10:00",
          reason: "Payroll cutoff moved for staffing", name: "Ben Santos", system: "aire_services", role: "owner"))),
      bundle_record("payroll_calendar_period_revision", aire_calendar_revision(403, period_id: 301, version: 1,
        cutoff_at: aire_policy_cutoff)),
      # The manager and the kiosk worker acknowledged the publication in effect (9 PM, 24h).
      bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(501, period_id: 301, user_id: 12, publication: 402,
        stage: "24h", created_at: "2026-12-16T22:00:00+10:00")),
      bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(502, period_id: 301, user_id: 11, publication: 402,
        stage: "24h", created_at: "2026-12-16T23:15:00+10:00")),
      # The same worker acknowledged the earlier 8 PM publication on Dec 11.
      bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(503, period_id: 301, user_id: 11, publication: 401,
        stage: "24h", created_at: "2026-12-11T08:00:00+10:00")),
      # A worker with no Payroll employee, and a publication that is not in the snapshot.
      bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(504, period_id: 301, user_id: 13, publication: 402,
        stage: "24h", created_at: "2026-12-16T23:30:00+10:00")),
      bundle_record("payroll_cutoff_acknowledgement", aire_cutoff_ack(505, period_id: 301, user_id: 11, publication: 999,
        stage: "24h", created_at: "2026-12-16T23:45:00+10:00"))
    ] + extra
  end
end
