# frozen_string_literal: true

# Canonical lock chain for user and company-assignment mutations, matching
# OrganizationCompanyTransfer, ModuleSwitch, EmployeeLinks, and
# AgencyNotices::NoticeService:
#
#   Organization (FOR KEY SHARE, sorted by id)
#   -> Company (FOR KEY SHARE, sorted by id)
#   -> User(s) (sorted by id: target with user_lock, actor/extra with FOR KEY SHARE)
#   -> CompanyAssignment / AuditLog
module UserCompanyAccessLocks
  class ClientAccessChanged < StandardError; end

  # For a client login's write, called with its company already locked: the
  # login must still be active, still reach this company, and not have become
  # view-only while the request waited for the lock. Deactivating a login or
  # taking a company away waits on the rows locked here, so it lands either
  # before this (refused) or after the write.
  def self.recheck_client!(user:, company:)
    ApplicationRecord.uncached do
      fresh = User.lock("FOR NO KEY UPDATE").find_by(id: user.id)
      CompanyAssignment.where(user_id: user.id, company_id: company.id).lock.load
      return if fresh&.client? && (user.client_viewer? || !fresh.client_viewer?) &&
        fresh.payroll_access_allowed?(deactivate_closed_practice: false) && fresh.can_access_company?(company.id)
    end

    raise ClientAccessChanged, "This workspace is read-only or your access has changed."
  end

  def self.with_locks(
    user:,
    actor:,
    company_ids: [],
    include_user_companies: true,
    user_lock: "FOR NO KEY UPDATE",
    user_ids: nil,
    organization_lock: "FOR KEY SHARE"
  )
    normalized_org_lock = OrganizationLock.normalize_mode(organization_lock)
    locked_company_ids = Array(company_ids)
    if include_user_companies
      locked_company_ids += [ user.company_id ] + user.company_assignments.pluck(:company_id)
    end
    locked_company_ids = locked_company_ids.compact.uniq.sort

    lock_user_ids = (Array(user_ids) + [ user.id, actor&.id ]).compact.uniq.sort

    expected_org_ids = if actor&.super_admin?
      ([ user.organization_id, actor.organization_id ] +
        Company.where(id: locked_company_ids).pluck(:organization_id) +
        User.where(id: lock_user_ids).pluck(:organization_id)).compact.uniq.sort
    else
      [ user.organization_id, actor&.organization_id ].compact.uniq.sort
    end

    ApplicationRecord.transaction do
      if expected_org_ids.any?
        if normalized_org_lock == "FOR KEY SHARE"
          OrganizationLock.lock_all!(expected_org_ids, mode: "FOR KEY SHARE", return_records: false)
        else
          # Acquire locks strictly in ascending organizations.id order, applying
          # the stronger organization_lock ONLY to the target user's organization
          # while keeping any other referenced organization (e.g. a super_admin
          # actor's own organization) on FOR KEY SHARE.
          expected_org_ids.each do |org_id|
            mode = org_id == user.organization_id ? normalized_org_lock : "FOR KEY SHARE"
            OrganizationLock.acquire!(org_id, mode: mode)
          end
        end
      end
      locked_companies = if locked_company_ids.any?
        Company.where(id: locked_company_ids).order(:id).lock("FOR KEY SHARE").to_a
      else
        []
      end

      if locked_companies.any? { |company| !expected_org_ids.include?(company.organization_id) }
        raise ModuleSwitch::OrganizationChanged,
          "Company organization changed while acquiring user/assignment locks"
      end

      locked_users = {}
      ApplicationRecord.uncached do
        lock_user_ids.each do |uid|
          lock_mode = uid == user.id ? user_lock : "FOR KEY SHARE"
          row = if uid == user.id
            User.lock(lock_mode).find(uid)
          else
            User.lock(lock_mode).find_by(id: uid)
          end
          locked_users[uid] = row if row
        end
      end

      locked_user = locked_users.fetch(user.id)
      locked_users.each_value do |locked_record|
        if locked_record.organization_id.present? && !expected_org_ids.include?(locked_record.organization_id)
          raise ModuleSwitch::OrganizationChanged,
            "User ##{locked_record.id} organization changed while acquiring user/assignment locks"
        end
      end
      if normalized_org_lock != "FOR KEY SHARE" && locked_user.organization_id != user.organization_id
        raise ModuleSwitch::OrganizationChanged,
          "User ##{locked_user.id} organization changed while acquiring user/assignment locks"
      end

      yield locked_user, locked_companies.index_by(&:id)
    end
  end
end
