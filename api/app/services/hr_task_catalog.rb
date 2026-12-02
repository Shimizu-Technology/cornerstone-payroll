# frozen_string_literal: true

class HrTaskCatalog
  Definition = Data.define(:label, :owner_party, :lifecycle_kind, :switch_key)

  ENTRIES = {
    "complete_your_w4" => Definition.new("Complete your W-4", "employee", "onboarding", "hr.w4_digital"),
    "give_withholding_letter_copy" => Definition.new("Give the employee a copy of the letter", "cornerstone", "standing", "hr.w4_digital"),
    "onboarding_paperwork" => Definition.new("Review onboarding paperwork", "client", "onboarding", "hr.checklists"),
    "employee_app_access" => Definition.new("Former-employee app access", "cornerstone", "offboarding", "hr.checklists"),
    "client_portal_access" => Definition.new("Review client portal access", "cornerstone", "offboarding", "hr.checklists"),
    "property_return" => Definition.new("Collect company property", "client", "offboarding", "hr.checklists"),
    "credential_cleanup" => Definition.new("Stop credential reminders", "cornerstone", "offboarding", "hr.checklists"),
    "support_order_notice" => Definition.new("Handle support order or garnishment notice", "client", "offboarding", "hr.checklists"),
    "personal_contact_on_file" => Definition.new("Confirm personal email and mailing address for the W-2GU", "client", "offboarding", "hr.checklists"),
    "final_pay" => Definition.new("Record final pay", "cornerstone", "offboarding", "hr.final_pay_proof"),
    "i9_section_1" => Definition.new("Record paper I-9 Section 1", "employee", "onboarding", "hr.i9_dates"),
    "i9_section_2" => Definition.new("Record paper I-9 Section 2", "client", "onboarding", "hr.i9_dates"),
    "i9_reverification" => Definition.new("Record I-9 reverification", "client", "standing", "hr.i9_dates"),
    "csed_new_hire_report" => Definition.new("Record Guam new-hire report", "client", "onboarding", "hr.new_hire_report"),
    "policy_ack" => Definition.new("Record paper policy acknowledgment", "employee", "standing", "hr.policies"),
    "credential_renewal" => Definition.new("Record credential renewal", "client", "standing", "hr.credentials")
  }.freeze

  OWNER_PARTIES = %w[client cornerstone employee].freeze
  SOURCE_TYPES = %w[employee_created status_event policy_version credential withholding_letter].freeze

  def self.fetch(task_key)
    ENTRIES.fetch(task_key)
  end
end
