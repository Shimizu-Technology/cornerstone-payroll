# frozen_string_literal: true

class ApplicationJob < ActiveJob::Base
  include ViewAsJobEnqueueGuard

  class_attribute :rls_mode, instance_writer: false

  # The click that queued this job travels with it, so what the job records
  # keeps that person's address (AuditRequestOrigin).
  def serialize
    @audit_origin ||= AuditRequestOrigin.current
    @audit_origin ? super.merge("audit_origin" => @audit_origin) : super
  end

  def deserialize(job_data)
    super
    @audit_origin = AuditRequestOrigin.from_job(job_data["audit_origin"])
  end

  def perform_now
    Current.prevent_view_as_side_effects!
    origin = @audit_origin || AuditRequestOrigin.current
    # Active Job handles retries and discards after the perform callbacks unwind.
    with_job_rls_scope do
      Current.with_isolated_actor(AuditActor.system_job(self)) do
        Current.set(audit_origin: origin, background_job: true) { super() }
      end
    end
  end

  private

  def with_job_rls_scope(&perform)
    case rls_mode
    when :system
      TenantScope.as_system(reason: self.class.name, &perform)
    when :record
      # A standalone worker receives a record ID, not a tenant ID. When run
      # inline by a tenant operation, the existing scope constrains the lookup.
      return yield if TenantScope.current

      TenantScope.as_system(reason: "#{self.class.name} resolves its work from a queued record ID", &perform)
    when :company
      return yield if TenantScope.current&.mode == "system"

      # A job run from the queue has its arguments deserialized only inside
      # perform_now's super, so read the company ID from them first.
      deserialize_arguments_if_needed
      TenantScope.with_company(arguments.first, &perform)
    else
      yield
    end
  end
end
