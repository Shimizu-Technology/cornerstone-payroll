# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe PayrollInvitation do
  # Committed identity fixtures let a second connection, like a super
  # admin's concurrent role change, contend on the real row. The resend
  # itself remains inside the example's rollback.
  before(:context) do
    @organization = FactoryBot.create(:organization, name: "Invitation lock #{SecureRandom.hex(6)}")
    @company = FactoryBot.create(:company, organization: @organization)
    @actor = FactoryBot.create(:user, company: @company, organization: @organization, role: "admin")
    @invitee = FactoryBot.create(:user, company: @company, organization: @organization, role: "accountant",
      email: "lock-invitee-#{SecureRandom.hex(4)}@example.test", invitation_status: "pending",
      clerk_id: "pending_#{SecureRandom.uuid}", clerk_invitation_id: "inv_old")
  end

  after(:context) do
    User.where(id: [ @invitee.id, @actor.id ]).delete_all
    @company.destroy!
    @organization.finance_books.each(&:destroy!)
    @organization.delete
  end

  let(:clerk) { instance_double(ClerkInvitationService, configured?: true) }

  # Tries a super admin's promotion of the invitee from another database
  # session without waiting: :promoted, or the lock error that held it off.
  def promote_from_another_session
    config = ApplicationRecord.connection_db_config.configuration_hash
    outcome = Queue.new
    worker = Thread.new do
      PG.connect({ host: config[:host], port: config[:port], dbname: config[:database], user: config[:username],
        password: config[:password] }.compact) do |connection|
        connection.exec("SET lock_timeout = '200ms'")
        connection.exec_params("UPDATE users SET role = $1 WHERE id = $2", [ User.roles.fetch("org_admin"), @invitee.id ])
        outcome << :promoted
      end
    rescue PG::LockNotAvailable => error
      outcome << error.class
    end
    Timeout.timeout(10) { worker.join }
    outcome.pop
  end

  it "holds the invitee's row from the privilege check through Clerk's revoke, so a promotion can't land in between" do
    promotion_at_revoke = nil
    allow(clerk).to receive(:invitation_status).with("inv_old").and_return("pending")
    allow(clerk).to receive(:revoke_invitation).with("inv_old") do
      promotion_at_revoke = promote_from_another_session
      { success: true }
    end
    allow(clerk).to receive(:create_invitation).and_return(success: true, invitation_id: "inv_new")

    result = described_class.new(clerk: clerk).send_invite(@invitee, redirect_url: "https://app.example.test/login", actor: @actor)

    expect(promotion_at_revoke).to eq(PG::LockNotAvailable)
    expect(result).to include(success: true, invitation_id: "inv_new")
    expect(clerk).to have_received(:create_invitation).with(hash_including(public_metadata: hash_including(role: "accountant")))
    expect(@invitee.reload).to have_attributes(role: "accountant", clerk_invitation_id: "inv_new")
  end
end
