# frozen_string_literal: true

module CheckPayees
  # Suggests, and with apply: true saves, a company's saved payees from its own
  # past standalone payments (Checks & payments Phase D). A name counts once
  # case and whitespace are normalized ("TREASURER  of guam" = "Treasurer of
  # Guam"), and only from active payments (not voided, not superseded by a
  # payroll check) that aren't contractor payments. A name needs 2 or more
  # such payments. Rerunning adds nothing new: a name that already has a saved
  # payee, active or deactivated, is left as it is. A name a saved payee can't
  # hold (longer than 255 characters, say) is reported under :invalid with
  # the reason, in the preview and on apply. It is never shortened, and it
  # doesn't stop the valid names from being saved.
  #
  # Reads and writes only the given company; run it inside
  # TenantScope.with_company for that company.
  class Seeder
    MIN_PAYMENTS = 2

    Candidate = Data.define(:name, :payments, :default_check_type)

    def initialize(company:)
      @company = company
    end

    def candidates
      payments.group_by { |row| CheckPayee.name_key(row[:payable_to]) }.filter_map do |key, rows|
        next if key.blank? || rows.size < MIN_PAYMENTS

        Candidate.new(name: display_name(rows), payments: rows.size, default_check_type: most_common(rows, :check_type))
      end.sort_by { |candidate| [ -candidate.payments, candidate.name.downcase ] }
    end

    # Returns { created: [names], existing: [names], invalid: [{ name:, payments:, errors: }],
    # candidates: [Candidate] }. Without apply, :created lists the names that
    # would be saved. :candidates is the list read inside the same transaction
    # (under the lock), so a report built from it matches what was saved.
    def call(apply: false)
      result = { created: [], existing: [], invalid: [], candidates: [] }
      CheckPayee.transaction do
        # Serialize seeding with saved-payee writes for this company, in the
        # check write lock order (organization, then company) so seeding
        # can't deadlock with an organization transfer.
        CheckWriteLock.lock!(company_id: @company.id)
        # A transfer may have committed before the lock; audit under the
        # organization the company belongs to now.
        @company.reload
        known = CheckPayee.where(company_id: @company.id).pluck(:name).to_set { |name| CheckPayee.name_key(name) }
        result[:candidates] = candidates
        result[:candidates].each do |candidate|
          if known.include?(CheckPayee.name_key(candidate.name))
            result[:existing] << candidate.name
            next
          end

          payee = CheckPayee.new(company_id: @company.id, name: candidate.name, default_check_type: candidate.default_check_type)
          unless payee.valid?
            result[:invalid] << { name: candidate.name, payments: candidate.payments, errors: payee.errors.full_messages }
            next
          end

          result[:created] << candidate.name
          payee.save! if apply
        end
        record_audit!(result) if apply && result[:created].any?
      end
      result
    end

    private

    def payments
      NonEmployeeCheck.active.where(company_id: @company.id)
        .where.not(check_type: "contractor").where(payee_employee_id: nil)
        .order(:created_at, :id)
        .pluck(:payable_to, :check_type, :created_at)
        .map { |payable_to, check_type, created_at| { payable_to: payable_to.to_s.squish, check_type: check_type, created_at: created_at } }
    end

    # The spelling used most often; a tie goes to the most recent one.
    def display_name(rows)
      rows.group_by { |row| row[:payable_to] }
        .max_by { |spelling, uses| [ uses.size, uses.map { |row| row[:created_at] }.max, spelling ] }
        .first
    end

    def most_common(rows, field)
      rows.group_by { |row| row[field] }.max_by { |value, uses| [ uses.size, uses.map { |row| row[:created_at] }.max, value.to_s ] }.first
    end

    def record_audit!(result)
      AuditLog.record!(
        actor: AuditActor.system_job("Saved payee seeding"),
        organization_id: @company.organization_id,
        company_id: @company.id,
        action: "check_payees.seeded",
        record_type: "Company",
        record_id: @company.id,
        subject_name: @company.name,
        metadata: result.slice(:created, :existing, :invalid)
      )
    end
  end
end
