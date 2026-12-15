# frozen_string_literal: true

# Copies an organization's Tax Practice service catalog into its primary
# company's timekeeping work categories (#971), so staff can clock time
# against a service or task. Only catalog names cross into Payroll, never a
# client or any taxpayer data.
#
# While the legacy Tax app is still the timekeeping master, this stays off for
# every live organization: it runs only for a demo organization, or once the
# organization's Tax Practice timekeeping master (p4.05, TaxPracticeNativeMaster,
# turned on at the p4.08 cutover) makes the platform the master. Both the
# enqueue and the job check that gate. With the master on, a catalog change
# also refreshes the practice company's client, category and task choices
# (TimekeepingNativePracticeChoicesSyncJob).
#
# A synced category carries a code naming its source (TAXSVC-<id> for a
# service type, TAXTASK-<id> for a task). A full reconcile creates, renames,
# reactivates and archives only categories with those codes; a category staff
# made by hand is never changed, and a desired name that a hand-made category
# already uses is skipped.
module TaxServiceCatalogSync
  TYPE_CODE_PREFIX = "TAXSVC-"
  TASK_CODE_PREFIX = "TAXTASK-"
  NAME_LIMIT = 120
  # Codes match case-insensitively, like idx_timekeeping_work_categories_active_code,
  # so a hand-typed "taxsvc-5" is treated as the synced category it collides with.
  SYNCED_CODE = /\A(?:#{TYPE_CODE_PREFIX}|#{TASK_CODE_PREFIX})\d+\z/i
  SUPPRESSED_KEY = :tax_service_catalog_sync_suppressed

  Result = Data.define(:created, :renamed, :reactivated, :archived, :skipped)

  module_function

  def enabled_for?(organization)
    organization.present? && organization.active? && (organization.demo? || native_timekeeping_master?(organization))
  end

  # The organization's Tax Practice timekeeping master switch (p4.05). Off for
  # every live organization until the p4.08 cutover.
  def native_timekeeping_master?(organization)
    TaxPracticeNativeMaster.enabled?(organization)
  end

  # Runs the block with enqueue refusing every organization, so the Phase 4
  # historical import (#994) never pushes a legacy catalog into live
  # timekeeping before the native switchover, whatever enabled_for? says.
  def suppressed
    previous = ActiveSupport::IsolatedExecutionState[SUPPRESSED_KEY]
    ActiveSupport::IsolatedExecutionState[SUPPRESSED_KEY] = true
    yield
  ensure
    ActiveSupport::IsolatedExecutionState[SUPPRESSED_KEY] = previous
  end

  def suppressed?
    ActiveSupport::IsolatedExecutionState[SUPPRESSED_KEY] == true
  end

  # Called after a catalog change commits. Returns whether a category sync was
  # queued; with the Tax Practice timekeeping master on, it also queues the
  # practice company's choices refresh.
  def enqueue(organization, actor:)
    return false if suppressed?

    TimekeepingNativePracticeChoicesSyncJob.enqueue(organization)
    return false unless enabled_for?(organization) && organization.primary_company_id && actor&.id

    TaxServiceCatalogSyncJob.perform_later(organization.id, actor.id)
    true
  end

  # { code => name } for every active service type and every active task of
  # an active type. Call it inside a Tax scope for the organization.
  def desired_categories(organization)
    types = PracticeServiceType.for_organization(organization).active.ordered.to_a
    tasks = PracticeServiceTask.for_organization(organization).active.where(practice_service_type_id: types.map(&:id))
      .ordered.group_by(&:practice_service_type_id)
    types.each_with_object({}) do |type, desired|
      desired["#{TYPE_CODE_PREFIX}#{type.id}"] = category_name(type.name)
      tasks.fetch(type.id, []).each do |task|
        desired["#{TASK_CODE_PREFIX}#{task.id}"] = category_name("#{type.name}: #{task.name}")
      end
    end
  end

  # Truncated and stripped the way TimekeepingWorkCategory normalizes a name,
  # so an unchanged name never reads as a rename.
  def category_name(name)
    name.first(NAME_LIMIT).strip
  end

  # Applies desired to the company's categories and returns a Result, or nil
  # when the company is no longer in the organization. Call it inside
  # TenantScope.with_company(company_id). The company row lock serializes
  # concurrent syncs, including a first sync when no category exists yet.
  def reconcile!(organization:, company_id:, desired:, actor_id:)
    TimekeepingWorkCategory.transaction do
      next unless Company.lock("FOR NO KEY UPDATE").find_by(id: company_id, organization_id: organization.id)

      counts = Hash.new(0)
      categories = TimekeepingWorkCategory.where(company_id: company_id).lock.to_a
      synced = categories.select { |category| category.code.to_s.match?(SYNCED_CODE) }
      active_by_code = synced.select(&:active?).index_by { |category| category.code.upcase }
      taken_names = categories.select(&:active?).to_h { |category| [ category.name.downcase, category ] }

      synced.select(&:active?).each do |category|
        next if desired.key?(category.code.upcase)

        category.update!(status: "archived", archived_at: Time.current, archived_by_user_id: actor_id)
        taken_names.delete(category.name.downcase)
        counts[:archived] += 1
      end

      desired.each do |code, name|
        current = active_by_code[code]
        holder = taken_names[name.downcase]
        if current
          next if current.name == name
          next counts[:skipped] += 1 if holder && holder != current

          taken_names.delete(current.name.downcase)
          current.update!(name: name)
          taken_names[name.downcase] = current
          counts[:renamed] += 1
        elsif holder
          counts[:skipped] += 1
        elsif (archived = synced.reject(&:active?).select { |category| category.code.upcase == code }.max_by(&:id))
          archived.update!(name: name, status: "active", archived_at: nil, archived_by_user_id: nil)
          taken_names[name.downcase] = archived
          counts[:reactivated] += 1
        else
          created = TimekeepingWorkCategory.create!(company_id: company_id, name: name, code: code, created_by_user_id: actor_id)
          taken_names[name.downcase] = created
          counts[:created] += 1
        end
      end
      Result.new(**Result.members.to_h { |member| [ member, counts[member] ] })
    end
  end
end
