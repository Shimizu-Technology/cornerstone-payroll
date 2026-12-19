# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "TimeTracking::ExactLineCorrectionService concurrent commit receipts", :postgres_concurrency, :portal_notifications do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  def build_company_fixture(company:, actor:, second_staff:, batch_suffix:, pay_date: Date.new(2026, 11, 15))
    create(:company_assignment, user: actor, company: company) unless actor.company_id == company.id
    create(:company_assignment, user: second_staff, company: company) unless second_staff.company_id == company.id
    list_portal_recipient!(company, user: actor)
    list_portal_recipient!(company, user: second_staff)

    ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: actor, expected_id: nil, checks: {})

    employee = create(:employee, company: company, department: nil, pay_rate: 25, pay_frequency: "biweekly", filing_status: "single", allowances: 0)
    create(:employee_wage_rate, employee: employee, rate: 25, label: "Flight Hours", is_primary: true)
    workweek = CompanyWorkweek.create!(
      company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: "2026-01-01", confirmation_status: "confirmed", confirmed_by: actor,
      notes: "Concurrency test workweek", confirmed_at: Time.current
    )

    instance_id = SecureRandom.uuid
    user_uuid = SecureRandom.uuid
    source = create(
      :time_tracking_source,
      company: company,
      source_type: "custom",
      remote_source_identifier: "fixture_time",
      expected_source_instance_id: instance_id,
      source_protocol: "shimizu_time_payroll",
      source_protocol_version: "1.0",
      source_capabilities: %w[finalized_batch_v2 exact_line_receipts_v2],
      identity_verified_at: Time.current
    )

    original_period = create(:pay_period, company: company, start_date: "2026-10-01", end_date: "2026-10-15", pay_date: "2026-10-30")
    next_period = create(:pay_period, company: company, start_date: "2026-10-16", end_date: "2026-10-31", pay_date: pay_date)

    item = create(
      :payroll_item,
      company: company, employee: employee, pay_period: original_period,
      pay_rate: 25, hours_worked: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, wage_rate_hours: []
    )
    PayrollCalculator.for(employee, item).calculate
    item.save!
    original_period.update!(status: "committed", committed_at: Time.current)
    employee.ytd_totals_for(2026).add_payroll_item!(item)
    CompanyYtdTotal.find_or_create_by!(company: company, year: 2026).add_payroll_item!(item)
    company.assign_check_numbers!([ item ])
    item.reload
    item.update!(check_printed_at: Time.current)
    item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay,
      user: actor,
      delivered_on: item.pay_period.pay_date,
      delivery_method: "hand_delivery",
      attestation: true,
      evidence_reference: "Synthetic verified delivery #{batch_suffix}"
    )

    original_import = build_import(
      company: company, source: source, workweek: workweek, period: original_period,
      instance_id: instance_id, user_uuid: user_uuid, hours: 4, kind: "current",
      batch_id: "ORIG-#{batch_suffix}", status: "applied"
    )
    next_import = build_import(
      company: company, source: source, workweek: workweek, period: next_period,
      instance_id: instance_id, user_uuid: user_uuid, hours: -1, kind: "correction",
      batch_id: "NEXT-#{batch_suffix}", status: "previewed"
    )

    TimeTrackingEmployeeMapping.create!(
      company: company, time_tracking_source: source, employee: employee,
      source_user_id: "42", source_user_uuid: user_uuid
    )
    TimeTracking::EntryAllocationRecorder.new(
      time_tracking_import: original_import,
      payroll_item: item.reload,
      source_employee: original_import.raw_payload["employees"].first
    ).call

    {
      company: company,
      source: source,
      original_import: original_import,
      next_import: next_import,
      actor: actor
    }
  end

  def build_import(company:, source:, workweek:, period:, instance_id:, user_uuid:, hours:, kind:, batch_id:, status:)
    raw = build_aire_batch_payload(batch_id: batch_id, start_date: period.start_date.iso8601, end_date: period.end_date.iso8601)
    raw["source"] = "fixture_time"
    raw["integration"] = {
      "protocol" => "shimizu_time_payroll", "protocol_version" => "1.0",
      "source_instance_id" => instance_id, "source_type" => "fixture_time",
      "capabilities" => %w[finalized_batch_v2 exact_line_receipts_v2]
    }
    raw["exclusions"] = []
    row = raw["employees"].first
    row["source_user_uuid"] = user_uuid
    line = row["adjustments"].first
    line["source_user_uuid"] = user_uuid
    line["source_kind"] = kind
    line["source_time_entry_version"] = kind == "current" ? 0 : 1
    %w[total_hours regular_hours].each { |key| row[key] = hours; line[key] = hours; raw["summary"][key] = hours }
    raw["summary"]["exclusion_count"] = 0
    raw["summary"]["current_count"] = kind == "current" ? 1 : 0
    raw["summary"]["correction_count"] = kind == "correction" ? 1 : 0
    raw["issues"]["pending_approval_count"] = 0
    raw["issues"]["negative_adjustment_count"] = hours.negative? ? 1 : 0
    raw["export"]["checksum"] = TimeTracking::CanonicalPayload.checksum(raw.except("export"))
    processed = TimeTracking::BatchImportPreviewService.new(pay_period: period, source: source).send(:process, raw, workweek: workweek)
    create(
      :time_tracking_import,
      pay_period: period, time_tracking_source: source, status: status,
      external_batch_id: batch_id, external_batch_checksum: raw["export"]["checksum"],
      source_payload_hash: raw["export"]["checksum"], contract_version: "2.0",
      source_cutoff_at: Time.iso8601(raw["cutoff_at"]), raw_payload: raw, processed_payload: processed
    )
  end

  it "commits concurrently for two operators across two companies in the same org without deadlocking on users FK locks" do
    org = nil
    companies = []
    users = []
    tax_table = nil
    created_tax_table = false
    t1 = nil
    t2 = nil
    abort_barrier = nil

    begin
      tax_table = TaxTable.find_by(tax_year: 2026)
      unless tax_table
        tax_table = create(:tax_table, tax_year: 2026)
        created_tax_table = true
      end
      org = create(:organization, slug: "conc-exact-#{SecureRandom.hex(6)}")
      suffix1 = "C1-#{SecureRandom.hex(3)}"
      suffix2 = "C2-#{SecureRandom.hex(3)}"
      company1 = create(:company, organization: org, name: "Concurrency Co #{suffix1}", auto_create_fit_check: false)
      company2 = create(:company, organization: org, name: "Concurrency Co #{suffix2}", auto_create_fit_check: false)
      companies = [ company1, company2 ]

      user_a = create(:user, organization: org, company: company1, role: "org_admin", email: "operator.a.#{SecureRandom.hex(4)}@example.test", name: "Operator A")
      user_b = create(:user, organization: org, company: company2, role: "org_admin", email: "operator.b.#{SecureRandom.hex(4)}@example.test", name: "Operator B")
      users = [ user_a, user_b ]

      fx1 = build_company_fixture(company: company1, actor: user_a, second_staff: user_b, batch_suffix: suffix1)
      fx2 = build_company_fixture(company: company2, actor: user_b, second_staff: user_a, batch_suffix: suffix2)

      payloads_by_batch = {
        fx1[:original_import].external_batch_id => fx1[:original_import].raw_payload,
        fx1[:next_import].external_batch_id => fx1[:next_import].raw_payload,
        fx2[:original_import].external_batch_id => fx2[:original_import].raw_payload,
        fx2[:next_import].external_batch_id => fx2[:next_import].raw_payload
      }
      allow_any_instance_of(TimeTracking::Client).to receive(:payroll_batch) { |_client, batch_id:| payloads_by_batch.fetch(batch_id) }
      allow_any_instance_of(TimeTrackingCorrectionReceipt).to receive(:dispatch!).and_return(true)

      svc1 = TimeTracking::ExactLineCorrectionService.new(
        import: fx1[:next_import], actor: user_a, source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500"
      )
      svc2 = TimeTracking::ExactLineCorrectionService.new(
        import: fx2[:next_import], actor: user_b, source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500"
      )
      preview1 = svc1.preview
      preview2 = svc2.preview

      # Synchronize both threads right after acquiring @actor.lock! so if
      # PortalNotifications were still inside the lock block, both threads would
      # hold FOR UPDATE on their own user row while inserting deliveries referencing
      # the other operator's user row (guaranteed AB-BA deadlock).
      mutex = Mutex.new
      cv = ConditionVariable.new
      arrived = 0
      aborted = false
      barrier_error = nil
      deadline = nil

      wait_at_barrier = lambda do
        timeout_message = nil
        mutex.synchronize do
          arrived += 1
          cv.broadcast if arrived >= 2
          while arrived < 2 && !aborted
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if remaining <= 0
              timeout_message = "Barrier timed out waiting for concurrent workers to hold actor locks simultaneously"
              barrier_error ||= timeout_message
              aborted = true
              cv.broadcast
              break
            end

            cv.wait(mutex, remaining)
          end
        end
        raise timeout_message if timeout_message
      end

      abort_barrier = lambda do
        mutex.synchronize do
          aborted = true
          cv.broadcast
        end
      end

      allow(user_a).to receive(:lock!).and_wrap_original do |m, *args|
        res = m.call(*args)
        wait_at_barrier.call
        res
      end
      allow(user_b).to receive(:lock!).and_wrap_original do |m, *args|
        res = m.call(*args)
        wait_at_barrier.call
        res
      end

      with_portal_email do
        results = {}
        errors = {}
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0

        t1 = Thread.new do
          pool.with_connection do
            results[:c1] = svc1.confirm!(
              preview_token: preview1[:preview_token],
              reason: "Concurrent exact correction on company 1",
              acknowledge_accounting_only: true
            )
          end
        rescue StandardError => e
          errors[:c1] = e
          abort_barrier.call
        end

        t2 = Thread.new do
          pool.with_connection do
            results[:c2] = svc2.confirm!(
              preview_token: preview2[:preview_token],
              reason: "Concurrent exact correction on company 2",
              acknowledge_accounting_only: true
            )
          end
        rescue StandardError => e
          errors[:c2] = e
          abort_barrier.call
        end

        Timeout.timeout(15) do
          t1.join
          t2.join
        end

        expect(barrier_error).to be_nil, barrier_error
        expect(arrived).to eq(2), "Expected both concurrent workers to reach the actor-lock barrier simultaneously, got #{arrived}"
        expect(errors).to be_empty, "Expected zero concurrent errors/deadlocks, got: #{errors.transform_values { |e| "#{e.class}: #{e.message}" }}"
        expect(results[:c1]).to be_persisted
        expect(results[:c2]).to be_persisted

        receipt1 = results[:c1].corrective_payroll_item.pay_period.payroll_run_receipt
        receipt2 = results[:c2].corrective_payroll_item.pay_period.payroll_run_receipt
        expect(receipt1).to be_present
        expect(receipt2).to be_present

        event1 = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt1)
        event2 = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt2)
        expect(event1.deliveries.pluck(:user_id)).to contain_exactly(user_a.id, user_b.id)
        expect(event2.deliveries.pluck(:user_id)).to contain_exactly(user_a.id, user_b.id)
        expect(event1.deliveries.pluck(:channel).uniq).to eq([ "receipt_email" ])
        expect(event2.deliveries.pluck(:channel).uniq).to eq([ "receipt_email" ])
      end
    ensure
      abort_barrier&.call
      threads = [ t1, t2 ].compact
      threads.each do |thread|
        next if thread.join(5)

        thread.kill
        thread.join(5)
      end
      raise "Worker thread failed to exit before DB cleanup" if threads.any?(&:alive?)

      if companies.any? || org || users.any?
        company_ids = companies.map(&:id)
        pool.with_connection do |connection|
          connection.transaction do
            if company_ids.any?
              connection.execute("ALTER TABLE payroll_run_receipts DISABLE TRIGGER payroll_run_receipts_append_only")
              PayrollRunReceipt.where(company_id: company_ids).delete_all
              connection.execute("ALTER TABLE payroll_run_receipts ENABLE TRIGGER payroll_run_receipts_append_only")

              disposition_ids = TimeTrackingCorrectionDisposition.where(company_id: company_ids).select(:id)
              connection.execute("ALTER TABLE time_tracking_correction_receipts DISABLE TRIGGER immutable_time_tracking_correction_receipts")
              TimeTrackingCorrectionReceipt.where(time_tracking_correction_disposition_id: disposition_ids).delete_all
              connection.execute("ALTER TABLE time_tracking_correction_receipts ENABLE TRIGGER immutable_time_tracking_correction_receipts")

              connection.execute("ALTER TABLE time_tracking_correction_dispositions DISABLE TRIGGER immutable_time_tracking_correction_dispositions")
              TimeTrackingCorrectionDisposition.where(company_id: company_ids).delete_all
              connection.execute("ALTER TABLE time_tracking_correction_dispositions ENABLE TRIGGER immutable_time_tracking_correction_dispositions")

              connection.execute("ALTER TABLE time_tracking_entry_allocations DISABLE TRIGGER source_earning_capture_immutable")
              TimeTrackingEntryAllocation.where(company_id: company_ids).delete_all
              connection.execute("ALTER TABLE time_tracking_entry_allocations ENABLE TRIGGER source_earning_capture_immutable")

              TimeTrackingImport.where(time_tracking_source_id: TimeTrackingSource.where(company_id: company_ids).select(:id)).delete_all
              TimeTrackingEmployeeMapping.where(company_id: company_ids).delete_all
              TimeTrackingSource.where(company_id: company_ids).delete_all

              connection.execute("ALTER TABLE check_events DISABLE TRIGGER USER")
              CheckEvent.where(company_id: company_ids).delete_all
              connection.execute("ALTER TABLE check_events ENABLE TRIGGER USER")
              PayrollLiabilityEntry.where(company_id: company_ids).delete_all if defined?(PayrollLiabilityEntry)
              PayrollLiabilityPosting.where(company_id: company_ids).delete_all if defined?(PayrollLiabilityPosting)
              item_ids = PayrollItem.where(company_id: company_ids).select(:id)
              PayrollItemEarning.where(payroll_item_id: item_ids).delete_all
              PayrollItemDeduction.where(payroll_item_id: item_ids).delete_all
              PayrollItemFieldEntry.where(payroll_item_id: item_ids).delete_all
              PayrollItemFicaBasisProof.where(company_id: company_ids).delete_all if defined?(PayrollItemFicaBasisProof)
              PayrollItem.where(company_id: company_ids).update_all(correction_for_payroll_item_id: nil)
              PayrollItem.where(company_id: company_ids).delete_all
              CompanyYtdTotal.where(company_id: company_ids).delete_all
              emp_ids = Employee.where(company_id: company_ids).select(:id)
              EmployeeYtdTotal.where(employee_id: emp_ids).delete_all
              PayPeriod.where(company_id: company_ids).update_all(corrects_pay_period_id: nil, source_pay_period_id: nil, superseded_by_id: nil)
              PayPeriod.where(company_id: company_ids).delete_all
              CompanyWorkweek.where(company_id: company_ids).delete_all

              EmployeeWageRateVersion.where(employee_id: emp_ids).delete_all
              EmployeeWageRate.where(employee_id: emp_ids).delete_all
              EmployeeCompensationChange.where(employee_id: emp_ids).delete_all
              EmployeeStatusEvent.where(company_id: company_ids).delete_all
              Employee.where(company_id: company_ids).delete_all

              PortalNotificationDelivery.where(company_id: company_ids).delete_all
              PortalNotificationEvent.where(company_id: company_ids).delete_all
              PortalNotificationRecipient.where(company_id: company_ids).delete_all
              connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
              CompanyModuleSwitch.where(company_id: company_ids).delete_all
              connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
              with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_ids).delete_all }
              CompanyAssignment.where(company_id: company_ids).delete_all
            end

            with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: org.id).delete_all } if org
            User.where(id: users.map(&:id)).delete_all if users.any?
            Organization.where(id: org.id).update_all(primary_company_id: nil) if org
            FinanceBook.where(organization_id: org.id).delete_all if org
            Company.where(id: company_ids).delete_all if company_ids.any?
            Organization.where(id: org.id).delete_all if org
          end
        end
      end
      TaxTable.where(id: tax_table.id).delete_all if created_tax_table && tax_table
    end
  end
end
