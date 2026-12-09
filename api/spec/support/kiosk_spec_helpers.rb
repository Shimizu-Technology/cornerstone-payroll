# frozen_string_literal: true

# Kiosk companies without a settings row default to PIN only (spec 6.1), so
# specs that sign in with a worker number and PIN choose that mode first, the
# way Payroll staff would.
module KioskSpecHelpers
  module_function

  def use_worker_code_and_pin!(company, actor:)
    TenantScope.with_company(company.id) do
      Timekeeping::Kiosk.new.update_settings!(company: company, identification_mode: "worker_code_and_pin",
        authorize: ->(_locked) { actor })
    end
  end
end

# CREATE/DROP INDEX CONCURRENTLY can't run inside the transaction a rollback
# chain spec wraps around every step, so these specs run a concurrent index
# migration's index changes plainly. The migration's own spec proves the
# concurrent build outside a transaction.
module KioskPlainIndexMigration
  def add_index(*args, **options)
    super(*args, **options.except(:algorithm))
  end

  def remove_index(*args, **options)
    super(*args, **options.except(:algorithm))
  end

  def self.wrap(migration)
    migration.singleton_class.prepend(self)
    migration
  end
end
