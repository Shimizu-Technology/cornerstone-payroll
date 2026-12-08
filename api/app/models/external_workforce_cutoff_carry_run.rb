# frozen_string_literal: true

# One executed carry of AIRE cutoff history and acknowledgments into native
# timekeeping (p3.15, #888). An append-only receipt: the database refuses
# updates and deletes.
class ExternalWorkforceCutoffCarryRun < ApplicationRecord
  belongs_to :company
  belongs_to :snapshot, class_name: "ExternalWorkforceSnapshot"
  belongs_to :actor_user, class_name: "User"
  has_many :records, class_name: "ExternalWorkforceCutoffCarryRecord", foreign_key: :last_run_id, inverse_of: :last_run

  def readonly?
    persisted?
  end
end
