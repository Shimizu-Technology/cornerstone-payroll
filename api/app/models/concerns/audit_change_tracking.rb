# frozen_string_literal: true

# Hands every record saved or deleted during a web request that changes
# something to that request's AuditChanges, which the activity log entry then
# carries as before and after values. Outside such a request (a job, a rake
# task, a page view) there is no collector and this does nothing.
#
# update_all, insert_all and delete_all skip it, as they skip every callback.
module AuditChangeTracking
  extend ActiveSupport::Concern

  included do
    after_create { Current.audit_changes&.track(self, "created") }
    after_update { Current.audit_changes&.track(self, "updated") }
    after_destroy { Current.audit_changes&.track(self, "deleted") }
  end

  # update_columns (and update_column) skip callbacks, and the pay rate
  # services write through it.
  def update_columns(attributes)
    changes = Current.audit_changes or return super

    before = changes.column_values(self, attributes.keys)
    super.tap { |saved| changes.track_columns(self, before) if saved }
  end
end
