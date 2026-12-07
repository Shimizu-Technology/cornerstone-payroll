# frozen_string_literal: true

# An external worker (current or former) and the Payroll employee it maps to.
# The system only proposes; an operator decides with a reason. Login-link
# verification is separate and never binds or grants a sign-in.
class ExternalWorkforceIdentityMapping < ApplicationRecord
  DISPOSITIONS = %w[proposed matched ambiguous unmatched former_worker_archive_only deferred_for_resolution].freeze
  SYSTEM_DISPOSITIONS = %w[proposed ambiguous unmatched].freeze
  OPERATOR_DISPOSITIONS = %w[matched unmatched former_worker_archive_only deferred_for_resolution].freeze
  WORKER_STATUSES = %w[current former].freeze
  LOGIN_LINK_STATUSES = %w[unverified verified not_applicable_former mismatch_flagged].freeze
  PROPOSAL_BASES = %w[existing_time_tracking_mapping email_and_name].freeze

  belongs_to :company
  belongs_to :snapshot, class_name: "ExternalWorkforceSnapshot"
  belongs_to :worker_record, class_name: "ExternalWorkforceSnapshotRecord"
  belongs_to :employee, optional: true
  belongs_to :proposed_employee, class_name: "Employee", optional: true
  belongs_to :decided_by_user, class_name: "User", optional: true
  belongs_to :login_link_verified_by_user, class_name: "User", optional: true

  validates :disposition, inclusion: { in: DISPOSITIONS }
  validates :worker_status, inclusion: { in: WORKER_STATUSES }
  validates :login_link_status, inclusion: { in: LOGIN_LINK_STATUSES }
  validates :proposal_basis, inclusion: { in: PROPOSAL_BASES }, allow_nil: true

  def operator_decided?
    disposition_source == "operator"
  end
end
