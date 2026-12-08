# frozen_string_literal: true

module ExternalWorkforceHistory
  # Read payloads for the admin page: snapshots, their stored records, original
  # record retrieval with checksum verification, and worker mappings.
  class Workspace
    RECORDS_PER_PAGE = 50
    MAPPINGS_PER_PAGE = 50
    MAPPING_FILTERS = %w[all current former proposed matched ambiguous unmatched former_worker_archive_only
      deferred_for_resolution login_unverified login_mismatch_flagged].freeze

    def index(company:)
      snapshots = ExternalWorkforceSnapshot.where(company_id: company.id).order(created_at: :desc, id: :desc).limit(50).to_a
      stored = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshots.map(&:id))
        .group(:snapshot_id).count
      mappings = ExternalWorkforceIdentityMapping.where(company_id: company.id)
      {
        record_types: Contract::RECORD_TYPES.keys,
        snapshots: snapshots.map { |snapshot| snapshot_summary(snapshot, stored.fetch(snapshot.id, 0)) },
        # Choices for a match decision, including former (terminated) employees.
        employees: Employee.where(company_id: company.id).select(:id, :first_name, :middle_name, :last_name, :status)
          .order(:last_name, :first_name, :id).limit(2000).map { |employee| employee_payload(employee) },
        mapping_counts: {
          total: mappings.count,
          by_worker_status: mappings.group(:worker_status).count,
          by_disposition: mappings.group(:disposition).count,
          by_login_link_status: mappings.group(:login_link_status).count
        }
      }
    end

    def snapshot(company:, snapshot_id:)
      snapshot = find_snapshot!(company, snapshot_id)
      manifest = snapshot.manifest
      stored_counts = ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id)
        .group(:record_type).count.sort.to_h
      snapshot_summary(snapshot, stored_counts.values.sum).merge(
        manifest: manifest.except("chunks").merge("chunk_count" => manifest.fetch("chunks").size),
        expected_record_counts: manifest.fetch("record_counts").select { |_type, count| count.positive? }.sort.to_h,
        stored_record_counts: stored_counts
      )
    end

    def records(company:, snapshot_id:, record_type: nil, source_id: nil, page: 1)
      snapshot = find_snapshot!(company, snapshot_id)
      scope = ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id)
      scope = scope.where(record_type: record_type) if record_type.present?
      scope = scope.where(source_id: source_id.to_s.strip) if source_id.present?
      page = [ page.to_i, 1 ].max
      total = scope.count
      rows = scope.order(:record_type, :id).offset((page - 1) * RECORDS_PER_PAGE).limit(RECORDS_PER_PAGE)
        .select(:id, :record_type, :source_id, :payload_sha256, :payload_bytesize, :chunk_index, :created_at)
      {
        snapshot_id: snapshot.id,
        page: page,
        per_page: RECORDS_PER_PAGE,
        total: total,
        records: rows.map do |record|
          { id: record.id, record_type: record.record_type, source_id: record.source_id, payload_sha256: record.payload_sha256,
            payload_bytesize: record.payload_bytesize, chunk_index: record.chunk_index, created_at: record.created_at.iso8601 }
        end
      }
    end

    # Returns the exact stored bytes and a fresh checksum comparison.
    def record(company:, record_id:)
      record = ExternalWorkforceSnapshotRecord.find_by(id: record_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
      raise Error.new("record_not_found", "Source record not found.", status: :not_found) unless record

      SnapshotVerifier.new.verify_record(record).merge(
        snapshot_id: record.snapshot_id, source_system: record.source_system, chunk_index: record.chunk_index,
        canonical_payload: record.canonical_payload
      )
    end

    def mappings(company:, filter: "all", query: nil, page: 1)
      filter = filter.presence || "all"
      raise Error.new("filter_invalid", "Choose a valid worker filter.") unless filter.in?(MAPPING_FILTERS)

      scope = ExternalWorkforceIdentityMapping.where(company_id: company.id)
      scope = case filter
      when "all" then scope
      when "current", "former" then scope.where(worker_status: filter)
      when "login_unverified" then scope.where(login_link_status: "unverified")
      when "login_mismatch_flagged" then scope.where(login_link_status: "mismatch_flagged")
      else scope.where(disposition: filter)
      end
      if (text = query.to_s.strip.downcase.presence)
        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(text)}%"
        scope = scope.where("lower(source_display_name) LIKE :p OR lower(source_email) LIKE :p OR source_worker_id = :exact",
          p: pattern, exact: text)
      end
      page = [ page.to_i, 1 ].max
      total = scope.count
      rows = scope.order(:source_display_name, :id).offset((page - 1) * MAPPINGS_PER_PAGE).limit(MAPPINGS_PER_PAGE).to_a
      employee_ids = rows.flat_map { |row| [ row.employee_id, row.proposed_employee_id, *row.candidate_employee_ids ] }.compact.uniq
      employees = Employee.where(company_id: company.id, id: employee_ids).select(:id, :first_name, :middle_name, :last_name, :status).index_by(&:id)
      logins = IdentityMapper.payroll_login_employee_ids(company, rows.filter_map(&:employee_id))
      users = User.where(id: rows.flat_map { |row| [ row.decided_by_user_id, row.login_link_verified_by_user_id ] }.compact.uniq)
        .index_by(&:id)

      {
        filter: filter,
        page: page,
        per_page: MAPPINGS_PER_PAGE,
        total: total,
        mappings: rows.map { |row| mapping_payload(row, employees, logins, users) }
      }
    end

    def mapping(company:, mapping:)
      employees = Employee.where(company_id: company.id, id: [ mapping.employee_id, mapping.proposed_employee_id, *mapping.candidate_employee_ids ].compact)
        .select(:id, :first_name, :middle_name, :last_name, :status).index_by(&:id)
      logins = IdentityMapper.payroll_login_linked?(company, mapping.employee_id) ? Set[mapping.employee_id] : Set.new
      users = User.where(id: [ mapping.decided_by_user_id, mapping.login_link_verified_by_user_id ].compact).index_by(&:id)
      mapping_payload(mapping, employees, logins, users)
    end

    private

    def find_snapshot!(company, snapshot_id)
      snapshot = ExternalWorkforceSnapshot.find_by(id: snapshot_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
      raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless snapshot

      snapshot
    end

    def snapshot_summary(snapshot, stored_count)
      {
        id: snapshot.id,
        source_system: snapshot.source_system,
        snapshot_key: snapshot.snapshot_key,
        contract_version: snapshot.contract_version,
        status: snapshot.status,
        attempt_count: snapshot.attempt_count,
        expected_record_count: snapshot.expected_record_count,
        stored_record_count: stored_count,
        bundle_sha256: snapshot.bundle_sha256,
        manifest_sha256: snapshot.manifest_sha256,
        created_at: snapshot.created_at.iso8601,
        last_attempt_at: snapshot.last_attempt_at.iso8601,
        completed_at: snapshot.completed_at&.iso8601,
        verified_at: snapshot.verified_at&.iso8601,
        last_failure: snapshot.failure_code && {
          code: snapshot.failure_code, detail: failure_detail(snapshot), failed_at: snapshot.failed_at&.iso8601
        }
      }
    end

    # An interrupted or crashed import may carry a raw database or network
    # message from before messages were screened; show a plain sentence.
    def failure_detail(snapshot)
      return snapshot.failure_detail unless snapshot.failure_code == "interrupted"

      "The import stopped before it finished. Run the same import again to resume."
    end

    def mapping_payload(mapping, employees, logins, users)
      {
        id: mapping.id,
        lock_version: mapping.lock_version,
        source_system: mapping.source_system,
        source_worker_id: mapping.source_worker_id,
        source_display_name: mapping.source_display_name,
        source_email: mapping.source_email,
        worker_status: mapping.worker_status,
        worker_record_id: mapping.worker_record_id,
        snapshot_id: mapping.snapshot_id,
        disposition: mapping.disposition,
        disposition_source: mapping.disposition_source,
        proposal_basis: mapping.proposal_basis,
        proposed_employee: employee_payload(employees[mapping.proposed_employee_id]),
        candidates: mapping.candidate_employee_ids.filter_map { |id| employee_payload(employees[id]) },
        employee: employee_payload(employees[mapping.employee_id]),
        decision: mapping.decided_at && {
          by: users[mapping.decided_by_user_id]&.name, at: mapping.decided_at.iso8601, reason: mapping.decision_reason
        },
        login_link: {
          status: mapping.login_link_status,
          payroll_login_linked: mapping.employee_id.present? && logins.include?(mapping.employee_id),
          by: users[mapping.login_link_verified_by_user_id]&.name,
          at: mapping.login_link_verified_at&.iso8601,
          note: mapping.login_link_note
        }
      }
    end

    def employee_payload(employee)
      employee && { id: employee.id, name: employee.full_name, status: employee.status }
    end
  end
end
