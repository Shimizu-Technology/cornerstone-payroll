# frozen_string_literal: true

require "rails_helper"

RSpec.describe EncryptedDataReadiness do
  let(:employee) do
    create(
      :employee,
      ssn_encrypted: "123-45-6789",
      bank_routing_number_encrypted: "123456789",
      bank_account_number_encrypted: "987654321"
    )
  end

  def create_w4_assisted_session!(company:, employee:, staff:, manager_clerk_session_id: "sess_assisted_1")
    now = Time.current
    EmployeeW4AssistedSession.create!(
      company: company,
      employee: employee,
      form_kind: "w4",
      form_year: 2026,
      assisted_by_user: staff,
      assisted_by_role: "cornerstone_staff",
      launch_grant_digest: Digest::SHA256.hexdigest("grant_#{SecureRandom.hex(8)}"),
      launch_grant_expires_at: now + 2.minutes,
      assisted_id_type: "guam_driver_license",
      assisted_id_attested_at: now,
      manager_step_up_at: now,
      manager_auth_level: "second_factor",
      manager_session_ref_sha256: Digest::SHA256.hexdigest("mgr_#{SecureRandom.hex(8)}"),
      manager_clerk_session_id: manager_clerk_session_id,
      device_ip_address: "127.0.0.1",
      device_user_agent: "RSpec",
      status: "pending_handoff",
      started_at: now,
      expires_at: now + 30.minutes,
      visited_steps: {}
    )
  end

  def create_portal_notification_delivery!(company:, attempted_payload: { "to" => "worker@example.test", "subject" => "Notice" })
    event = PortalNotificationEvent.create!(
      organization_id: company.organization_id,
      company: company,
      event_type: "payroll_committed",
      category: "payroll_finalized",
      subject: company,
      dedupe_key: "readiness-#{SecureRandom.hex(6)}",
      recipient_status: "recipients",
      occurred_at: Time.current
    )
    PortalNotificationDelivery.create!(
      portal_notification_event: event,
      company: company,
      recipient_key: "user:#{SecureRandom.hex(4)}",
      channel: "email",
      delivery_mode: "immediate",
      status: "pending",
      deliver_after: Time.current,
      attempted_payload: attempted_payload
    )
  end

  def insert_tax_id_history!(employee:, tin:, w9_tin_key: nil, purpose: nil)
    access_purpose = purpose || (w9_tin_key ? "w9_capture" : "replace")
    fingerprint = Digest::SHA256.hexdigest("fp-#{SecureRandom.hex(8)}")
    key = w9_tin_key == :auto ? "ssn:1:#{fingerprint}" : w9_tin_key
    EmployeeTaxIdHistory.send(:with_access, access_purpose) do
      EmployeeTaxIdHistory.insert_all!([ {
        company_id: employee.company_id,
        employee_id: employee.id,
        tin_type: "ssn",
        tin_fingerprint: fingerprint,
        tin_fingerprint_key_version: 1,
        tin_encrypted: tin,
        w9_tin_key: key,
        recorded_at: Time.current
      } ], returning: false)
    end
  end

  it "covers every model and attribute declaring Active Record encrypts in app/models" do
    declared = {}
    Dir.glob(Rails.root.join("app/models/**/*.rb")).sort.each do |path|
      content = File.read(path)
      # Every symbol on an encrypts line, e.g. `encrypts :a, :b, deterministic: true`
      # declares :a and :b; option keys (`deterministic:`) are not symbols here.
      attrs = content.scan(/^\s*encrypts\s+(:\w+(?:\s*,\s*:\w+)*)/).flatten
        .flat_map { |list| list.scan(/:(\w+)/).flatten }.map(&:to_sym).sort
      next if attrs.empty?

      relative = Pathname.new(path).relative_path_from(Rails.root.join("app/models")).to_s.sub(/\.rb\z/, "")
      model = relative.camelize.constantize
      declared[model] = attrs
    end

    expect(declared).to include(
      TaxClient => %i[bank_account_number bank_routing_number date_of_birth spouse_dob],
      TaxDependent => [ :date_of_birth ],
      EmployeeTaxIdHistory => [ :tin_encrypted ],
      EmployeeW4AssistedSession => [ :manager_clerk_session_id ],
      EmployeeAccountLink => [ :profile_email_challenge ],
      PortalNotificationDelivery => [ :attempted_payload ]
    )
    expect(described_class.targets).to eq(declared)
  end

  it "reads every supported persisted encrypted value across all encrypted models" do
    staff = create(:user, company: employee.company, organization: employee.company.organization)
    source = TimeTrackingSource.create!(
      company: employee.company,
      name: "AIRE",
      source_type: "aire_services",
      base_url: "https://time.example.com",
      shared_secret: "shared-secret",
      active: false
    )
    request = create(:employee_change_request, employee: employee, company: employee.company)
    request.update!(sensitive_payload_encrypted: JSON.generate(proposed: { ssn_encrypted: "123-45-6789" }))
    session = UserSession.create!(
      user: staff,
      jti: SecureRandom.uuid,
      workos_access_token: "workos-access-token",
      expires_at: 1.hour.from_now
    )
    link = EmployeeAccountLink.create!(
      company: employee.company,
      employee: employee,
      user: staff,
      status: "active",
      profile_email_challenge: JSON.generate(code: "123456")
    )
    assisted = create_w4_assisted_session!(company: employee.company, employee: employee, staff: staff)
    delivery = create_portal_notification_delivery!(company: employee.company)
    insert_tax_id_history!(employee: employee, tin: "123-45-6789")
    insert_tax_id_history!(employee: employee, tin: "987-65-4321", w9_tin_key: :auto)

    expect(described_class.verify!).to be(true)
    expect(source.reload.shared_secret).to eq("shared-secret")
    expect(session.reload.workos_access_token).to eq("workos-access-token")
    expect(link.reload.profile_email_challenge).to include("123456")
    expect(assisted.reload.manager_clerk_session_id).to eq("sess_assisted_1")
    expect(delivery.reload.attempted_payload).to include("to" => "worker@example.test")
  end

  it "fails when a persisted encrypted value cannot be decrypted on Employee" do
    ActiveRecord::Encryption.without_encryption do
      employee.update_column(:ssn_encrypted, "not-valid-active-record-ciphertext")
    end

    expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
  end

  it "fails when a persisted encrypted value cannot be decrypted on EmployeeTaxIdHistory (W-4 or W-9)" do
    ActiveRecord::Encryption.without_encryption do
      insert_tax_id_history!(employee: employee, tin: "corrupt-w4-ciphertext")
    end

    expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
  end

  it "fails when a persisted encrypted value cannot be decrypted on EmployeeTaxIdHistory W-9 rows" do
    ActiveRecord::Encryption.without_encryption do
      insert_tax_id_history!(employee: employee, tin: "corrupt-w9-ciphertext", w9_tin_key: :auto)
    end

    expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
  end

  it "fails when a persisted encrypted value cannot be decrypted on EmployeeW4AssistedSession" do
    staff = create(:user, company: employee.company, organization: employee.company.organization)
    assisted = create_w4_assisted_session!(company: employee.company, employee: employee, staff: staff)
    ActiveRecord::Encryption.without_encryption do
      assisted.update_column(:manager_clerk_session_id, "not-valid-active-record-ciphertext")
    end

    expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
  end

  it "fails when a persisted encrypted value cannot be decrypted on EmployeeAccountLink" do
    staff = create(:user, company: employee.company, organization: employee.company.organization)
    link = EmployeeAccountLink.create!(company: employee.company, employee: employee, user: staff, status: "active")
    ActiveRecord::Encryption.without_encryption do
      link.update_column(:profile_email_challenge, "not-valid-active-record-ciphertext")
    end

    expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
  end

  it "fails when a persisted encrypted value cannot be decrypted on PortalNotificationDelivery" do
    delivery = create_portal_notification_delivery!(company: employee.company)
    ActiveRecord::Encryption.without_encryption do
      delivery.update_column(:attempted_payload, "not-valid-active-record-ciphertext")
    end

    expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
  end

  describe "Tax-isolated models (#971)" do
    let(:organization) { employee.company.organization }

    def create_tax_client!(organization)
      TenantScope.with_tax_staff(organization.id) do
        client = TaxClient.create!(organization: organization, first_name: "Readiness", last_name: "Sample",
          date_of_birth: "1980-01-02", spouse_dob: "1981-02-03", bank_routing_number: "011000015",
          bank_account_number: "123456789", bank_account_type: "checking")
        dependent = client.dependents.create!(organization: organization, name: "Readiness Child", date_of_birth: "2015-03-04")
        [ client, dependent ]
      end
    end

    def corrupt!(organization, record, column)
      TenantScope.with_tax_staff(organization.id) do
        ActiveRecord::Encryption.without_encryption { record.update_column(column, "not-valid-active-record-ciphertext") }
      end
    end

    it "reads TaxClient and TaxDependent rows under the audited Tax system scope, apart from Payroll's" do
      create_tax_client!(organization)
      scopes = {}
      read = Hash.new(0)
      allow(described_class).to receive(:verify_model!).and_wrap_original do |original, model, attributes|
        scopes[model] = TenantScope.current&.mode
        allow_any_instance_of(model).to receive(:date_of_birth).and_wrap_original { |m| m.call.tap { read[model] += 1 } } if model.in?([ TaxClient, TaxDependent ])
        original.call(model, attributes)
      end

      expect(described_class.verify!).to be(true)

      expect(scopes).to include(TaxClient => "tax_system", TaxDependent => "tax_system", Employee => "system")
      expect(read).to include(TaxClient => 1, TaxDependent => 1)
      entries = TenantScope.as_tax_system(reason: "Read spec Tax audit entries", actor: "spec") do
        TaxAuditLog.where(action: "encrypted_data_readiness").pluck(:actor_label, :event_category)
      end
      expect(entries).to eq([ [ "EncryptedDataReadiness", "system_scope" ] ])
      expect(TenantScope.as_system(reason: "Read spec Payroll audit entries") { AuditLog.where(action: "encrypted_data_readiness").count })
        .to eq(0)
    end

    it "fails when a persisted encrypted value cannot be decrypted on TaxClient" do
      client, = create_tax_client!(organization)
      corrupt!(organization, client, :bank_account_number)

      expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
    end

    it "fails when a persisted encrypted value cannot be decrypted on TaxDependent" do
      _, dependent = create_tax_client!(organization)
      corrupt!(organization, dependent, :date_of_birth)

      expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
    end

    context "under the real payroll_app role", :rls do
      include EnforcedRlsHelpers

      let(:connection) { ActiveRecord::Base.connection }

      before do
        allow(RlsContextGuard).to receive(:mode).and_return("raise")
        RlsDatabase.reset_isolated_runtime_cache!
      end

      after { RlsDatabase.reset_isolated_runtime_cache! }

      # Payroll's system scope sees no Tax row under RLS, so only the Tax
      # system scope can find this corrupt value.
      it "finds corrupt Tax ciphertext that Payroll's system scope can't see" do
        org = create(:organization)
        enforce_as_runtime_role!
        client, = create_tax_client!(org)
        corrupt!(org, client, :date_of_birth)
        expect(TenantScope.as_system(reason: "Prove Tax rows are hidden from Payroll system mode") { TaxClient.count }).to eq(0)

        expect { described_class.verify! }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
      end
    end
  end
end
