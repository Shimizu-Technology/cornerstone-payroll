# frozen_string_literal: true

module OnboardingForms
  # The company's "ask everyone for a new form" choice. Staff or a client
  # manager turns it on or off; every change is audited. Turning it on records
  # the time: anyone whose form arrived after that counts as done.
  module Settings
    module_function

    def update!(company:, actor:, redo_all:, request: nil)
      Current.prevent_view_as_side_effects!
      EmployeeLinks.require_invitation_management!(actor, company)
      on = ActiveModel::Type::Boolean.new.cast(redo_all) == true
      ApplicationRecord.transaction do
        setting = OnboardingFormSetting.lock.find_by(company_id: company.id) || OnboardingFormSetting.new(company: company)
        next setting if setting.persisted? && setting.redo_all? == on

        setting.update!(redo_all_since: (Time.current if on), updated_by: actor)
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "onboarding_form#redo_all_#{on ? 'on' : 'off'}", record_type: "OnboardingFormSetting", record_id: setting.id,
          subject_name: company.name, event_category: "compliance", metadata: { redo_all: on },
          ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id
        )
        setting
      end
    end
  end
end
