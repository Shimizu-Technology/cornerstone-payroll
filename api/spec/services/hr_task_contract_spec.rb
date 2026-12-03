# frozen_string_literal: true

require "rails_helper"

RSpec.describe "C5 HR task contract" do
  it "publishes all task families, owner parties and source types" do
    expect(HrTaskCatalog::ENTRIES.keys).to contain_exactly(
      "onboarding_paperwork", "employee_app_access", "client_portal_access", "property_return",
      "credential_cleanup", "support_order_notice", "personal_contact_on_file", "final_pay",
      "i9_section_1", "i9_section_2", "i9_reverification", "csed_new_hire_report",
      "policy_ack", "credential_renewal", "complete_your_w4", "give_withholding_letter_copy"
    )
    expect(HrTaskCatalog::OWNER_PARTIES).to eq(%w[client cornerstone employee])
    expect(HrTaskCatalog::SOURCE_TYPES).to eq(%w[employee_created status_event policy_version credential withholding_letter])
    HrTaskCatalog::ENTRIES.each_value do |definition|
      expect(ModuleSwitch::KEYS).to include(definition.switch_key)
      expect(HrTaskCatalog::OWNER_PARTIES).to include(definition.owner_party)
    end
  end

  it "publishes the writer keyword interfaces" do
    expect(HrTaskWriter.method(:seed!).parameters).to eq([
      [ :keyreq, :employee ], [ :keyreq, :task_key ], [ :keyreq, :source_type ],
      [ :keyreq, :source_id ], [ :keyreq, :module_switch_id ], [ :key, :source_version ],
      [ :key, :owner_party ], [ :key, :due_on ], [ :key, :due_basis ], [ :key, :instructions ]
    ])
    expect(HrTaskWriter.method(:complete!).parameters).to eq([
      [ :keyreq, :task ], [ :keyreq, :actor ], [ :key, :note ], [ :key, :status ], [ :key, :lock_version ], [ :key, :completed_on ]
    ])
  end
end
