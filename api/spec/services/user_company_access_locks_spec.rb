# frozen_string_literal: true

require "rails_helper"

RSpec.describe UserCompanyAccessLocks do
  let!(:org_a) { create(:organization, name: "Org A") }
  let!(:org_b) { create(:organization, name: "Org B") }
  let!(:low_org) { [ org_a, org_b ].min_by(&:id) }
  let!(:high_org) { [ org_a, org_b ].max_by(&:id) }
  let!(:low_company) { create(:company, organization: low_org, name: "Low Co") }
  let!(:high_company) { create(:company, organization: high_org, name: "High Co") }

  def capture_org_lock_sql
    queries = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      next if payload[:name] == "SCHEMA"
      next unless sql.include?('"organizations"') && sql.match?(/\bFOR\s+(KEY\s+SHARE|SHARE|NO\s+KEY\s+UPDATE|UPDATE)\b/)

      queries << sql
    end
    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    [ result, queries ]
  end

  it "defaults to FOR KEY SHARE across all referenced organizations" do
    actor = create(:user, organization: low_org, company: low_company, role: "super_admin")
    target = create(:user, organization: high_org, company: high_company, role: "manager")

    held = nil
    described_class.with_locks(user: target, actor: actor) do |_locked_user, _companies|
      held = {
        low_org.id => OrganizationLock.held_mode(low_org.id),
        high_org.id => OrganizationLock.held_mode(high_org.id)
      }
    end

    expect(held).to eq(
      low_org.id => "FOR KEY SHARE",
      high_org.id => "FOR KEY SHARE"
    )
  end

  it "acquires locks in ascending org ID order with FOR NO KEY UPDATE only on the target user's org (actor org < target org)" do
    actor = create(:user, organization: low_org, company: low_company, role: "super_admin")
    target = create(:user, organization: high_org, company: high_company, role: "manager")

    held = nil
    _, sql = capture_org_lock_sql do
      described_class.with_locks(
        user: target,
        actor: actor,
        organization_lock: "FOR NO KEY UPDATE"
      ) do |locked_user, _companies|
        expect(locked_user.id).to eq(target.id)
        held = {
          low_org.id => OrganizationLock.held_mode(low_org.id),
          high_org.id => OrganizationLock.held_mode(high_org.id)
        }
      end
    end

    expect(held).to eq(
      low_org.id => "FOR KEY SHARE",
      high_org.id => "FOR NO KEY UPDATE"
    )
    expect(sql.size).to eq(2)
    expect(sql[0]).to include("FOR KEY SHARE")
    expect(sql[1]).to include("FOR NO KEY UPDATE")
  end

  it "acquires locks in ascending org ID order with FOR NO KEY UPDATE only on the target user's org (target org < actor org)" do
    actor = create(:user, organization: high_org, company: high_company, role: "super_admin")
    target = create(:user, organization: low_org, company: low_company, role: "manager")

    held = nil
    _, sql = capture_org_lock_sql do
      described_class.with_locks(
        user: target,
        actor: actor,
        organization_lock: "FOR NO KEY UPDATE"
      ) do |locked_user, _companies|
        expect(locked_user.id).to eq(target.id)
        held = {
          low_org.id => OrganizationLock.held_mode(low_org.id),
          high_org.id => OrganizationLock.held_mode(high_org.id)
        }
      end
    end

    expect(held).to eq(
      low_org.id => "FOR NO KEY UPDATE",
      high_org.id => "FOR KEY SHARE"
    )
    expect(sql.size).to eq(2)
    expect(sql[0]).to include("FOR NO KEY UPDATE")
    expect(sql[1]).to include("FOR KEY SHARE")
  end

  it "fails fast if an unsupported organization_lock mode is passed" do
    actor = create(:user, organization: low_org, company: low_company, role: "org_admin")
    target = create(:user, organization: low_org, company: low_company, role: "manager")

    expect do
      described_class.with_locks(user: target, actor: actor, organization_lock: "INVALID") { :never }
    end.to raise_error(ArgumentError, /Unsupported organization lock mode/)
  end
end
