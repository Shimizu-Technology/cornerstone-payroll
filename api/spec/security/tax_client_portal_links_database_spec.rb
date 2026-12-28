# frozen_string_literal: true

require "rails_helper"

# p3.02 (#983): tax_client_account_links is an isolated Tax RLS table outside
# every Payroll protected table set, with forced RLS, composite tenant keys,
# non-self authorization basis DB checks, and two ACL-verified SECURITY DEFINER
# lookup functions proven under the real non-owner payroll_app runtime role.
RSpec.describe "Tax Client Portal links database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, name: "Harbor Tax Org", portal_host_label: "harbor-tax") }
  let!(:org_b) { create(:organization, name: "Coral Tax Org", portal_host_label: "coral-tax") }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:company_b) { create(:company, organization: org_b) }
  let!(:admin_a) { create(:user, organization: org_a, company: company_a, role: :org_admin) }
  let!(:admin_b) { create(:user, organization: org_b, company: company_b, role: :org_admin) }
  let!(:dual_user) do
    create(:user, organization: org_a, company: company_a, role: :client,
      email: "dual.portal.db@example.test", name: "Synthetic Dual User")
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def enable_client_portal!(org, actor)
    TenantScope.as_system(reason: "Enable client portal switch in DB spec") do
      OrganizationModuleSwitch.create!(
        organization: org,
        key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current,
        turned_on_by: actor
      )
    end
  end

  def create_tax_client!(org, label)
    TenantScope.with_tax_staff(org.id) do
      TaxClient.create!(
        organization: org,
        first_name: label,
        last_name: "Taxpayer",
        email: "#{label.downcase}@example.test"
      )
    end
  end

  def create_disclosure_consent!(org, client, actor)
    stage = TenantScope.with_tax_staff(org.id) do
      TaxWorkflowStage.find_by(organization: org) ||
        TaxWorkflowStage.create!(organization: org, name: "Intake", slug: "intake", position: 1)
    end
    tax_return = TenantScope.with_tax_staff(org.id) do
      TaxReturn.create!(
        organization: org,
        tax_client: client,
        tax_year: 2026,
        return_type: "individual",
        form_type: "1040",
        jurisdiction: "guam",
        stage: stage
      )
    end
    quarantine_key = TaxDocumentStorage.key_for(
      TaxDocumentStorage::QUARANTINE_PREFIX,
      organization_id: org.id,
      tax_return_id: tax_return.id,
      filename: "signed-consent.pdf"
    )
    vault_key = TaxDocumentStorage.key_for(
      TaxDocumentStorage::VAULT_PREFIX,
      organization_id: org.id,
      tax_return_id: tax_return.id,
      filename: "signed-consent.pdf"
    )
    doc = TenantScope.with_tax_staff(org.id) do
      TaxReturnDocument.create!(
        organization: org,
        tax_return: tax_return,
        tax_client: client,
        category: "other",
        filename: "signed-consent.pdf",
        content_type: "application/pdf",
        byte_size: 1024,
        checksum_sha256: "a" * 64,
        quarantine_key: quarantine_key,
        scan_status: "pending",
        upload_source: "staff",
        uploaded_by: actor
      )
    end
    TenantScope.as_tax_system(reason: "Settle spec consent document", actor: "rspec") do
      TaxReturnDocument.where(id: doc.id).update_all(
        scan_status: "clean",
        scanned_at: Time.current,
        storage_key: vault_key,
        quarantine_key: nil
      )
    end
    TenantScope.with_tax_staff(org.id) do
      TaxReturnConsent.create!(
        organization: org,
        tax_client: client,
        consent_kind: "disclosure",
        purpose_key: "portal_third_party_access",
        recipient_name: "Authorized Family Member",
        disclosure_version: "2026.1",
        disclosure_text_sha256: "b" * 64,
        signature_method: "staff_offline",
        signer_name: "#{client.first_name} #{client.last_name}",
        signature_evidence_document: doc.reload,
        granted_at: 1.hour.ago,
        expires_at: 1.year.from_now,
        copy_delivered_at: 1.hour.ago,
        copy_delivery_channel: "email",
        created_by: actor
      )
    end
  end

  it "registers tax_client_account_links and both portal lookup functions outside every Payroll set" do
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)

    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("tax_client_account_links")
    expect(RlsTables::ISOLATED_PROTECTED_TABLES).to include("tax_client_account_links")
    expect(RlsTables::PROTECTED_TABLES).not_to include("tax_client_account_links")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).not_to include("tax_client_account_links")
    expect(RlsDatabase.table_status(connection).pluck("table")).not_to include("tax_client_account_links")

    status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "tax_client_account_links" }
    expect(status).to include(
      "installed" => true,
      "enabled" => true,
      "forced" => true,
      "policy" => true,
      "policies" => %w[
        tax_isolation:*:restrictive
        tax_portal_select:r:permissive
        tax_portal_update:w:permissive
        tax_staff:*:permissive
        tax_system:*:permissive
      ]
    )
    # p3.03 (#984): the portal may update only its acting link, and only
    # notification_preference.
    update_policy = connection.select_one("SELECT qual, with_check FROM pg_policies " \
      "WHERE tablename = 'tax_client_account_links' AND policyname = 'tax_portal_update'")
    expect(update_policy.values).to all(include("app_try_tax_portal_link_id()", "'active'", "app_try_tax_client_id()"))
    expect(DatabaseIntegrity.snapshot_sql(connection)).to include("CREATE OR REPLACE TRIGGER #{TaxClientPortalCoreGuards::GUARD_TRIGGER_NAME}")

    [
      TaxClientPortalGuards::LINKS_FOR_USER_SIGNATURE,
      TaxClientPortalGuards::INVITE_BY_DIGEST_SIGNATURE
    ].each do |signature|
      expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS).to include(signature => "s")
      expect(RlsDatabase.isolated_function_status(connection).fetch(signature)).to include(
        "installed" => true,
        "security_definer" => true,
        "volatility" => "s",
        "search_path_pinned" => true,
        "row_security_off" => true,
        "public_can_execute" => false,
        "grant_option_granted" => false
      )
    end

    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    expect(File.read(Rails.root.join("db/rls_runtime_role.sql")))
      .to include("GRANT EXECUTE ON FUNCTION #{TaxClientPortalGuards::LINKS_FOR_USER_SIGNATURE} TO payroll_app")
      .and include("GRANT EXECUTE ON FUNCTION #{TaxClientPortalGuards::INVITE_BY_DIGEST_SIGNATURE} TO payroll_app")
  end

  it "enforces Tax RLS isolation and TenantScope.with_tax_portal link_id under payroll_app" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    expect(RlsDatabase.verify_runtime!(connection)).to be(true)

    client_a1 = create_tax_client!(org_a, "Alpha")
    client_a2 = create_tax_client!(org_a, "Second")
    client_b1 = create_tax_client!(org_b, "Bravo")

    link_a1 = TenantScope.with_tax_staff(org_a.id) do
      TaxClientAccountLink.create!(
        organization: org_a,
        tax_client: client_a1,
        user: dual_user,
        relationship: "self",
        status: "active",
        accepted_at: Time.current
      )
    end
    link_a2 = TenantScope.with_tax_staff(org_a.id) do
      TaxClientAccountLink.create!(
        organization: org_a,
        tax_client: client_a2,
        user: dual_user,
        relationship: "spouse",
        authorization_basis: "joint_return_spouse",
        status: "active",
        accepted_at: Time.current
      )
    end
    pending_sibling = TenantScope.with_tax_staff(org_a.id) do
      _, digest = TaxClientAccountLink.generate_invite_token
      TaxClientAccountLink.create!(
        organization: org_a,
        tax_client: client_a1,
        relationship: "spouse",
        authorization_basis: "joint_return_spouse",
        status: "invited",
        invited_email: "spouse.sibling@example.test",
        invite_token_digest: digest,
        invite_expires_at: 7.days.from_now
      )
    end
    TenantScope.with_tax_staff(org_b.id) do
      TaxClientAccountLink.create!(
        organization: org_b,
        tax_client: client_b1,
        user: dual_user,
        relationship: "business_owner",
        authorization_basis: "entity_officer",
        status: "active",
        accepted_at: Time.current
      )
    end

    # Tax staff sees only its own organization's links.
    TenantScope.with_tax_staff(org_a.id) do
      expect(TaxClientAccountLink.pluck(:id)).to match_array([ link_a1.id, link_a2.id, pending_sibling.id ])
    end

    co_contact = create(:user, organization: org_a, company: nil, role: :tax_client,
      email: "co.contact.db@example.test", name: "Synthetic Co Contact")
    co_contact_link = TenantScope.with_tax_staff(org_a.id) do
      TaxClientAccountLink.create!(
        organization: org_a,
        tax_client: client_a1,
        user: co_contact,
        relationship: "spouse",
        authorization_basis: "joint_return_spouse",
        status: "active",
        accepted_at: Time.current
      )
    end

    # Portal scope sees ONLY active links on the scoped tax_client_id (never pending
    # invitations with invite_token_digest/invited_email), records link_id on Context,
    # updates only the acting link's notification_preference (p3.03, #984), and
    # refuses every other UPDATE plus INSERT/DELETE in portal scope.
    TenantScope.with_tax_portal(org_a.id, client_a1.id, link_id: link_a1.id) do
      expect(TenantScope.current.link_id).to eq(link_a1.id)
      expect(connection.select_value("SELECT app_try_tax_portal_link_id()")).to eq(link_a1.id)
      expect(TaxClientAccountLink.pluck(:id)).to contain_exactly(link_a1.id, co_contact_link.id)
      expect(TaxClientAccountLink.where(id: pending_sibling.id).count).to eq(0)

      # Identical nesting or inner call without link_id succeeds; conflicting link_id raises.
      TenantScope.with_tax_portal(org_a.id, client_a1.id) do
        expect(TaxClientAccountLink.count).to eq(2)
        expect(connection.select_value("SELECT app_try_tax_portal_link_id()")).to eq(link_a1.id)
      end
      expect {
        TenantScope.with_tax_portal(org_a.id, client_a1.id, link_id: link_a2.id) { nil }
      }.to raise_error(TenantScope::ConflictingContextError)

      expect(connection.exec_update(
        "UPDATE tax_client_account_links SET notification_preference = 'none' WHERE id = #{link_a1.id}"
      )).to eq(1)
      # Another contact's link on the same client is outside the acting-link fence.
      expect(connection.exec_update(
        "UPDATE tax_client_account_links SET notification_preference = 'none' WHERE id = #{co_contact_link.id}"
      )).to eq(0)
      {
        "status = 'revoked', revoked_at = now()" => /tax_client_account_link_portal_guarded/,
        "relationship = 'self', authorization_basis = 'self'" => /tax_client_account_link_portal_guarded/,
        "user_id = #{co_contact.id}" => /tax_client_account_link_portal_guarded/,
        "notification_preference = 'email', authorization_notes = 'planted'" => /tax_client_account_link_portal_guarded/
      }.each do |assignment, pattern|
        refused(pattern) { connection.exec_update("UPDATE tax_client_account_links SET #{assignment} WHERE id = #{link_a1.id}") }
      end
      # Moving the acting link to another client fails the policy's WITH CHECK.
      refused(/row-level security|tax_client_account_link_portal_guarded|foreign key/) do
        connection.exec_update("UPDATE tax_client_account_links SET tax_client_id = #{client_a2.id} WHERE id = #{link_a1.id}")
      end
      expect(connection.exec_update(
        "UPDATE tax_client_account_links SET user_id = #{dual_user.id}, status = 'active' WHERE id = #{pending_sibling.id}"
      )).to eq(0)
      expect(connection.exec_update(
        "UPDATE tax_client_account_links SET notification_preference = 'none' WHERE id = #{link_a2.id}"
      )).to eq(0)
      refused(/row-level security/) do
        connection.execute(
          "INSERT INTO tax_client_account_links (organization_id, tax_client_id, relationship, status, created_at, updated_at) " \
          "VALUES (#{org_a.id}, #{client_a1.id}, 'self', 'invited', now(), now())"
        )
      end
      refused(/permission denied/) do
        connection.exec_delete("DELETE FROM tax_client_account_links WHERE id = #{link_a1.id}")
      end
    end

    # Without an acting link the portal can't update any link.
    TenantScope.with_tax_portal(org_a.id, client_a1.id) do
      expect(connection.exec_update("UPDATE tax_client_account_links SET notification_preference = 'email'")).to eq(0)
    end

    # Even in Tax staff scope, payroll_app holds no DELETE on tax_client_account_links.
    TenantScope.with_tax_staff(org_a.id) do
      expect(TaxClientAccountLink.find(link_a1.id).notification_preference).to eq("none")
      # Staff edits are outside the portal-only column guard.
      expect(connection.exec_update(
        "UPDATE tax_client_account_links SET authorization_notes = 'Staff note' WHERE id = #{link_a1.id}"
      )).to eq(1)
      refused(/permission denied/) do
        connection.exec_delete("DELETE FROM tax_client_account_links WHERE id = #{link_a1.id}")
      end
    end

    # Payroll company scope sees zero rows from both direct query and tax_portal_links_for_user.
    TenantScope.with_company(company_a.id) do
      expect(TaxClientAccountLink.count).to eq(0)
      expect(TaxClientAccountLink.active_links_for_user(dual_user.id)).to eq([])
      refused(/row-level security/) do
        connection.execute(
          "INSERT INTO tax_client_account_links (organization_id, tax_client_id, relationship, status, created_at, updated_at) " \
          "VALUES (#{org_a.id}, #{client_a1.id}, 'self', 'invited', now(), now())"
        )
      end
    end
    TenantScope.as_system(reason: "Prove Payroll system scope cannot read portal links") do
      expect(TaxClientAccountLink.count).to eq(0)
    end
    expect { TaxClientAccountLink.count }.to raise_error(TenantScope::MissingContextError, /tax_client_account_links/)
  end

  it "enforces non-self authorization_basis DB CHECK, composite tenant FKs, org pinning, and unique active index" do
    enforce_as_runtime_role!
    client_a = create_tax_client!(org_a, "Alpha")
    client_b = create_tax_client!(org_b, "Bravo")

    TenantScope.as_tax_system(reason: "Verify DB constraints on tax_client_account_links", actor: "rspec") do
      # Non-self active link without authorization_basis is refused by DB CHECK.
      refused(/tax_client_account_links_non_self_active_basis_check/) do
        connection.execute(<<~SQL)
          INSERT INTO tax_client_account_links
            (organization_id, tax_client_id, user_id, relationship, status, accepted_at, created_at, updated_at)
          VALUES (#{org_a.id}, #{client_a.id}, #{dual_user.id}, 'spouse', 'active', now(), now(), now())
        SQL
      end

      # sec_7216_disclosure_consent active link without tax_return_consent_id is refused by DB CHECK.
      refused(/tax_client_account_links_sec_7216_consent_active_check/) do
        connection.execute(<<~SQL)
          INSERT INTO tax_client_account_links
            (organization_id, tax_client_id, user_id, relationship, authorization_basis, status, accepted_at, created_at, updated_at)
          VALUES (#{org_a.id}, #{client_a.id}, #{dual_user.id}, 'parent', 'sec_7216_disclosure_consent', 'active', now(), now(), now())
        SQL
      end

      # Cross-org tax_client_id is refused by composite tenant FK.
      refused(/fk_tax_client_account_links_tax_client_tenant/) do
        connection.execute(<<~SQL)
          INSERT INTO tax_client_account_links
            (organization_id, tax_client_id, relationship, status, created_at, updated_at)
          VALUES (#{org_a.id}, #{client_b.id}, 'self', 'invited', now(), now())
        SQL
      end

      active_link = TaxClientAccountLink.create!(
        organization: org_a,
        tax_client: client_a,
        user: dual_user,
        relationship: "self",
        status: "active",
        accepted_at: Time.current
      )

      # Moving organization_id is refused by refuse_tax_organization_change trigger.
      refused(/never move to another organization/) do
        connection.execute("UPDATE tax_client_account_links SET organization_id = #{org_b.id} WHERE id = #{active_link.id}")
      end

      # Duplicate active link for (organization_id, tax_client_id, user_id) is refused.
      expect {
        connection.transaction(requires_new: true) do
          TaxClientAccountLink.create!(
            organization: org_a,
            tax_client: client_a,
            user: dual_user,
            relationship: "self",
            status: "active",
            accepted_at: Time.current
          )
        end
      }.to raise_error(ActiveRecord::RecordNotUnique)

      # After revoking, a new active link can be created for the same user and client.
      active_link.revoke!(actor: admin_a, reason: "Re-issued")
      reissued = TaxClientAccountLink.create!(
        organization: org_a,
        tax_client: client_a,
        user: dual_user,
        relationship: "self",
        status: "active",
        accepted_at: Time.current
      )
      expect(reissued).to be_persisted
    end
  end

  it "runs tax_portal_links_for_user and tax_portal_invite_by_digest safely under payroll_app" do
    enforce_as_runtime_role!
    enable_client_portal!(org_a, admin_a)
    enable_client_portal!(org_b, admin_b)

    client_a = create_tax_client!(org_a, "Alpha")
    client_b = create_tax_client!(org_b, "Bravo")
    consent_b = create_disclosure_consent!(org_b, client_b, admin_b)

    raw_token, digest = TaxClientAccountLink.generate_invite_token
    expect(raw_token).to be_present

    link_a = TenantScope.with_tax_staff(org_a.id) do
      TaxClientAccountLink.create!(
        organization: org_a,
        tax_client: client_a,
        user: dual_user,
        relationship: "self",
        status: "active",
        accepted_at: Time.current
      )
    end
    link_b = TenantScope.with_tax_staff(org_b.id) do
      TaxClientAccountLink.create!(
        organization: org_b,
        tax_client: client_b,
        user: dual_user,
        relationship: "authorized_representative",
        authorization_basis: "sec_7216_disclosure_consent",
        tax_return_consent: consent_b,
        status: "active",
        accepted_at: Time.current
      )
    end
    invite_b = TenantScope.with_tax_staff(org_b.id) do
      TaxClientAccountLink.create!(
        organization: org_b,
        tax_client: client_b,
        relationship: "self",
        status: "invited",
        invite_token_digest: digest,
        invite_expires_at: 2.days.from_now,
        invited_by: admin_b,
        invited_email: "invitee@example.test"
      )
    end

    # Cross-org lookup works before any scope and inside Payroll as_system (for /auth/me),
    # returns zero rows inside Payroll with_company, and pins to the active client inside tax_portal.
    links = TaxClientAccountLink.active_links_for_user(dual_user.id)
    expect(links.map(&:id)).to eq([ link_a.id, link_b.id ])
    expect(links.map(&:portal_host_label)).to eq([ "harbor-tax", "coral-tax" ])

    TenantScope.as_system(reason: "Verify /auth/me switcher lookup in system scope") do
      expect(TaxClientAccountLink.active_links_for_user(dual_user.id).map(&:id)).to eq([ link_a.id, link_b.id ])
    end

    TenantScope.with_company(company_a.id) do
      expect(TaxClientAccountLink.active_links_for_user(dual_user.id)).to eq([])
    end

    TenantScope.with_tax_portal(org_a.id, client_a.id) do
      expect(TaxClientAccountLink.active_links_for_user(dual_user.id).map(&:id)).to eq([ link_a.id ])
    end

    # Revoking the §7216 disclosure consent immediately removes the consent-gated link.
    TenantScope.with_tax_staff(org_b.id) do
      consent_b.revoke!(actor: admin_b, reason: "Taxpayer withdrew disclosure consent")
    end
    expect(TaxClientAccountLink.active_links_for_user(dual_user.id).map(&:id)).to eq([ link_a.id ])

    # Turning off org.tax_practice.client_portal immediately removes org A's link.
    TenantScope.as_system(reason: "Turn off client portal switch in DB spec") do
      OrganizationModuleSwitch.where(
        organization: org_a,
        key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY
      ).update_all(turned_off_at: Time.current, off_reason: "Paused")
    end
    expect(TaxClientAccountLink.active_links_for_user(dual_user.id)).to be_empty

    # tax_portal_invite_by_digest answers before any scope, never inside Payroll scopes.
    found_invite = TaxClientAccountLink.lookup_invite_by_digest(digest)
    expect(found_invite).not_to be_nil
    expect(found_invite.id).to eq(invite_b.id)
    expect(found_invite.organization_id).to eq(org_b.id)

    TenantScope.with_company(company_a.id) do
      expect(TaxClientAccountLink.lookup_invite_by_digest(digest)).to be_nil
    end
    TenantScope.as_system(reason: "Verify Payroll as_system cannot look up portal invites") do
      expect(TaxClientAccountLink.lookup_invite_by_digest(digest)).to be_nil
    end
  end
end
