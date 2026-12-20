# frozen_string_literal: true

# Onboarding slice 2 specs: gates, people and a pre-engagement contractor.
# Every name and number here is fictional.
module OnboardingSlice2Helpers
  def slice2_client_portal!(company, manager_actions: {}, enabled: true)
    TenantScope.with_company(company.id) do
      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2026, 1, 1))
          .merge(client_portal_enabled: enabled,
            options: { "client_portal" => { "manager_actions" => manager_actions.transform_keys(&:to_s) } })
      )
    end
  end

  def slice2_w9_digital_on!(company, admin)
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
    end
  end

  def slice2_form_requests_on!(company, admin)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil) unless ModuleSwitch.on?(company, "hr.checklists")
      ModuleSwitch.turn_on!(company, ModuleSwitch::FORM_REQUESTS_KEY, actor: admin, expected_id: nil,
        checks: { "manager_two_step" => "Synthetic managers set up", "manager_walkthrough" => "Synthetic walkthrough passed" },
        session_claims: second_factor_claims(admin))
    end
  end

  def slice2_gates_on!(company, admin, manager_actions: {})
    slice2_client_portal!(company, manager_actions: manager_actions)
    slice2_w9_digital_on!(company, admin)
    slice2_form_requests_on!(company, admin)
  end

  def slice2_intake!(company, actor, first_name: "Riley", last_name: "Fictional", email: "riley.fictional@example.test",
                     contractor_type: "individual", business_name: nil)
    TenantScope.with_company(company.id) do
      W9IntakeContractors::Create.call!(company: company, actor: actor, attrs: {
        first_name: first_name, last_name: last_name, email: email, contractor_type: contractor_type,
        business_name: business_name
      }).employee
    end
  end

  def slice2_engage_attrs(overrides = {})
    { hire_date: PayrollBusinessClock.today.iso8601, contractor_pay_type: "flat_fee", pay_rate: "500",
      pay_frequency: "biweekly" }.merge(overrides)
  end

  def slice2_sign_via_invite!(company, employee, actor, entries: synthetic_w9_entries)
    ceremony = W9CeremonyVersion.where(status: "approved").first || create_approved_w9_ceremony!
    invite = W9InviteService.create!(company: company, employee: employee, actor: actor,
      recipient_email: employee.email, email_binding_confirmed: true).invite
    code = send_w9_code!(invite)
    verified = verify_w9_code!(invite, code)
    args = {
      company: company, employee: employee.reload, entries: entries, ceremony_version_id: ceremony.id, invite: verified.invite,
      auth_method: "invite_email_otp", session_ref_sha256: verified.invite.otp_session_digest,
      ip_address: "127.0.0.1", user_agent: "RSpec"
    }
    preview = W9SigningService.new(**args).preview!
    W9SigningService.new(**args, payload_sha256: preview.fetch(:payload_sha256), preview_token: preview.fetch(:preview_token),
      typed_name: entries.fetch("line1_name")).call!
  end
end
