# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe ClerkInvitationService do
  around do |example|
    previous = ENV["CLERK_SECRET_KEY"]
    ENV["CLERK_SECRET_KEY"] = "sk_test_synthetic"
    example.run
  ensure
    ENV["CLERK_SECRET_KEY"] = previous
  end

  describe "#create_phone_user" do
    let(:users_url) { "https://api.clerk.com/v1/users" }

    it "makes a phone user with the chosen password and the given metadata, and returns its ids" do
      create = stub_request(:post, users_url)
        .with(body: { phone_number: [ "+16715550123" ], password: "Fictional-Pass-2026",
                      public_metadata: { payroll_user_id: 7, payroll_sign_in: "phone" }, skip_user_requirement: true }.to_json)
        .to_return(status: 200, body: { id: "user_phone", phone_numbers: [ { id: "idn_phone", phone_number: "+16715550123" } ] }.to_json)

      result = described_class.new.create_phone_user(phone_number: "+16715550123", password: "Fictional-Pass-2026",
        public_metadata: { payroll_user_id: 7, payroll_sign_in: "phone" })

      expect(result).to eq(success: true, user_id: "user_phone", phone_number_id: "idn_phone")
      expect(create).to have_been_requested.once
    end

    it "names a taken phone and a refused password, and fails closed on any other answer" do
      stub_request(:post, users_url).to_return(
        { status: 422, body: { errors: [ { code: "form_identifier_exists", message: "taken" } ] }.to_json },
        { status: 422, body: { errors: [ { code: "form_password_pwned", message: "pwned",
                                           long_message: "Password has been found in an online data breach." } ] }.to_json },
        { status: 200, body: { id: "../instance" }.to_json },
        { status: 500, body: "{}" }
      )
      service = described_class.new
      create = -> { service.create_phone_user(phone_number: "+16715550123", password: "x-password", public_metadata: {}) }

      expect(create.call).to include(success: false, conflict: :phone_taken, status_code: 422)
      expect(create.call).to include(success: false, password_rejected: true, error: "Password has been found in an online data breach.")
      expect(create.call).to include(success: false)
      expect(create.call).to include(success: false, status_code: 500)
      expect(service.create_phone_user(phone_number: "6715550123", password: "x", public_metadata: {})).to include(success: false)
      expect(service.create_phone_user(phone_number: "+16715550123", password: "", public_metadata: {})).to include(password_rejected: true)
    end

    it "reads every error: a taken phone wins over a refused password, and only password messages pass on" do
      stub_request(:post, users_url).to_return(
        { status: 422, body: { errors: [ { code: "form_password_pwned", long_message: "Breached password." },
                                         { code: "form_identifier_exists", long_message: "That phone number is taken." } ] }.to_json },
        { status: 422, body: { errors: [ { code: "form_password_length_too_short", long_message: "Too short." },
                                         { code: "form_param_format_invalid", long_message: "Something about the phone." } ] }.to_json }
      )
      service = described_class.new
      create = -> { service.create_phone_user(phone_number: "+16715550123", password: "x-password", public_metadata: {}) }

      taken = create.call
      expect(taken).to include(conflict: :phone_taken)
      expect(taken).not_to have_key(:password_rejected)
      expect(create.call).to include(password_rejected: true, error: "Too short.")
    end

    it "reserves the phone as the second step, and sets a new password ending other sessions" do
      reserve = stub_request(:patch, "https://api.clerk.com/v1/phone_numbers/idn_phone")
        .with(body: { reserved_for_second_factor: true }.to_json)
        .to_return(status: 200, body: { id: "idn_phone", reserved_for_second_factor: true }.to_json)
      password = stub_request(:patch, "#{users_url}/user_phone")
        .with(body: { password: "Another-Fictional-2026", sign_out_of_other_sessions: true }.to_json)
        .to_return(status: 200, body: { id: "user_phone" }.to_json)
      service = described_class.new

      expect(service.reserve_phone_for_second_factor("idn_phone")).to eq(success: true)
      expect(service.reserve_phone_for_second_factor("../x")).to include(success: false)
      expect(service.update_user_password("user_phone", "Another-Fictional-2026")).to eq(success: true)
      expect(reserve).to have_been_requested.once
      expect(password).to have_been_requested.once
    end

    it "checks a password, telling a wrong one apart from a Clerk that can't answer" do
      verify = stub_request(:post, "#{users_url}/user_phone/verify_password").with(body: { password: "Fictional-Pass-2026" }.to_json)
        .to_return({ status: 200, body: { verified: true }.to_json }, { status: 422, body: "{}" }, { status: 404, body: "{}" },
          { status: 429, body: "{}" }, { status: 500, body: "{}" }, { status: 200, body: "{}" })
      service = described_class.new
      answers = Array.new(6) { service.verify_password("user_phone", "Fictional-Pass-2026") }

      expect(answers).to eq([ :verified, :wrong, :wrong, nil, nil, :wrong ])
      expect(service.verify_password("user_phone", "")).to eq(:wrong)
      expect(service.verify_password("../instance", "Fictional-Pass-2026")).to be_nil
      expect(verify).to have_been_requested.times(6)
    end

    it "makes a ticket good for one minute" do
      stub_request(:post, "https://api.clerk.com/v1/sign_in_tokens").with(body: { user_id: "user_phone", expires_in_seconds: 60 }.to_json)
        .to_return({ status: 200, body: { token: "ticket" }.to_json }, { status: 500, body: "{}" })
      service = described_class.new

      expect(service.create_sign_in_ticket("user_phone")).to eq("ticket")
      expect(service.create_sign_in_ticket("user_phone")).to be_nil
      expect(service.create_sign_in_ticket("../instance")).to be_nil
    end

    it "summarizes how a Clerk user can sign in" do
      summary = described_class.phone_summary(
        "phone_numbers" => [
          { "phone_number" => "+16715550123", "reserved_for_second_factor" => false, "verification" => { "status" => "verified" } },
          { "phone_number" => "+16715550777", "reserved_for_second_factor" => true, "verification" => { "status" => "verified" } },
          { "phone_number" => "+16715550888", "verification" => { "status" => "unverified" } }
        ],
        "email_addresses" => [], "external_accounts" => [], "username" => nil, "password_enabled" => false, "totp_enabled" => true
      )

      expect(summary).to eq(verified_phones: [ "+16715550123", "+16715550777" ], sign_in_phones: [ "+16715550123" ],
        second_factor_phones: [ "+16715550777" ], email_count: 0,
        other_logins: false, password_enabled: false, totp_enabled: true)
      expect(described_class.phone_summary(nil)).to eq({})
    end
  end

  describe "two-step reset calls" do
    let(:users_url) { "https://api.clerk.com/v1/users" }
    let(:service) { described_class.new }

    it "tells a missing Clerk user apart from one Clerk couldn't return" do
      stub_request(:get, "#{users_url}/user_found").to_return(status: 200, body: { id: "user_found", two_factor_enabled: true }.to_json)
      stub_request(:get, "#{users_url}/user_gone").to_return(status: 404, body: "{}")
      stub_request(:get, "#{users_url}/user_down").to_return(status: 503, body: "{}")
      stub_request(:get, "#{users_url}/user_slow").to_timeout

      expect(service.lookup_user("user_found")).to eq(user: { "id" => "user_found", "two_factor_enabled" => true })
      expect(service.lookup_user("user_gone")).to eq(missing: true)
      expect(service.lookup_user("user_down")).to be_nil
      expect(service.lookup_user("user_slow")).to be_nil
      expect(service.lookup_user("../instance")).to be_nil
    end

    it "deletes MFA, backup codes and passkeys with the secret key and reports Clerk's answer" do
      mfa = stub_request(:delete, "#{users_url}/user_target/mfa")
        .with(headers: { "Authorization" => "Bearer sk_test_synthetic" })
        .to_return(status: 200, body: { user_id: "user_target" }.to_json)
      stub_request(:delete, "#{users_url}/user_target/backup_code").to_return(status: 500, body: "{}")
      stub_request(:delete, "#{users_url}/user_target/passkeys/pk_gone").to_return(status: 404, body: "{}")
      stub_request(:delete, "#{users_url}/user_target/passkeys/pk_live").to_return(status: 200, body: { deleted: true }.to_json)

      expect(service.disable_mfa("user_target")).to be(true)
      expect(mfa).to have_been_made.once
      expect(service.delete_backup_codes("user_target")).to be(false)
      # An already-absent passkey isn't counted as deleted by this call.
      expect(service.delete_passkey("user_target", "pk_gone")).to eq(:absent)
      expect(service.delete_passkey("user_target", "pk_live")).to eq(:deleted)
      expect(service.delete_passkey("user_target", "../mfa")).to be(false)
      expect(service.disable_mfa("not-a-user")).to be(false)
    end
  end

  describe "#revoke_user_sessions" do
    let(:sessions_url) { "https://api.clerk.com/v1/sessions" }

    def session_page(subject, sessions, offset: nil, status: "active")
      query = { user_id: subject, status: status, limit: "100" }
      query[:offset] = offset.to_s if offset
      stub_request(:get, sessions_url).with(query: query)
    end

    def revoke_stub(id, status: 200)
      stub_request(:post, "#{sessions_url}/#{id}/revoke").to_return(status: status, body: "{}")
    end

    it "lists every page before revoking, then confirms nothing targeted is left" do
      first = Array.new(100) { |index| { id: "sess_a#{index}" } }
      session_page("user_closed", first).to_return(status: 200, body: first.to_json).then
        .to_return(status: 200, body: "[]")
      session_page("user_closed", [], offset: 100).to_return(status: 200, body: [ { id: "sess_old" }, { id: "not-a-session" } ].to_json)
      stub_request(:post, %r{\A#{sessions_url}/sess_[a-z0-9]+/revoke\z}).to_return(status: 200, body: "{}")

      expect(described_class.new.revoke_user_sessions("user_closed")).to eq(success: true, revoked: 101)
      expect(a_request(:post, "#{sessions_url}/sess_old/revoke")).to have_been_made.once
      expect(described_class.new.revoke_user_sessions("../users")).to include(success: false)
    end

    it "counts an already-ended or missing session as revoked" do
      session_page("user_closed", []).to_return(status: 200, body: [ { id: "sess_gone" }, { id: "sess_ended" } ].to_json)
        .then.to_return(status: 200, body: "[]")
      revoke_stub("sess_gone", status: 404)
      revoke_stub("sess_ended", status: 400)
      stub_request(:get, "#{sessions_url}/sess_ended").to_return(status: 200, body: { id: "sess_ended", status: "revoked" }.to_json)

      expect(described_class.new.revoke_user_sessions("user_closed")).to eq(success: true, revoked: 2)
    end

    it "fails when a revocation is refused or a session is still active afterwards, so the job retries" do
      session_page("user_closed", []).to_return(status: 200, body: [ { id: "sess_one" } ].to_json)
      revoke_stub("sess_one", status: 500)
      stub_request(:get, "#{sessions_url}/sess_one").to_return(status: 200, body: { id: "sess_one", status: "active" }.to_json)
      expect(described_class.new.revoke_user_sessions("user_closed")).to include(success: false, revoked: 0)

      revoke_stub("sess_one")
      expect(described_class.new.revoke_user_sessions("user_closed")).to include(success: false, revoked: 1)
    end

    describe "#end_live_sessions" do
      # Each status lists once, then again for the confirming pass.
      def listings(active:, pending:, active_after: [], pending_after: [])
        session_page("user_reset", [], status: "active").to_return(status: 200, body: active.to_json)
          .then.to_return(status: 200, body: active_after.to_json)
        session_page("user_reset", [], status: "pending").to_return(status: 200, body: pending.to_json)
          .then.to_return(status: 200, body: pending_after.to_json)
      end

      it "ends active and pending sessions and confirms each one" do
        listings(active: [ { id: "sess_live", status: "active", last_active_at: 1_765_000_000_000 } ],
          pending: [ { id: "sess_task", status: "pending" } ])
        live = revoke_stub("sess_live")
        task = revoke_stub("sess_task")

        expect(described_class.new.end_live_sessions("user_reset")).to eq(
          listed: true, complete: true,
          sessions: [
            { id: "sess_task", status: "pending", last_active_at: nil, result: "ended" },
            { id: "sess_live", status: "active", last_active_at: Time.zone.at(1_765_000_000).iso8601, result: "ended" }
          ]
        )
        expect(live).to have_been_made.once
        expect(task).to have_been_made.once
      end

      it "lists pending before active, so a session that finishes its task between the two listings is still seen" do
        listings(active: [], pending: [])
        service = described_class.new
        allow(service).to receive(:sessions_with_status).and_call_original

        service.list_live_sessions("user_reset")

        expect(service).to have_received(:sessions_with_status).with("user_reset", "pending").ordered
        expect(service).to have_received(:sessions_with_status).with("user_reset", "active").ordered
      end

      it "reads a session whose revoke failed by its ID before reporting it ended, even when the confirming listing misses it" do
        stub_const("#{described_class}::SESSION_PAGE_CAP", 1)
        stuck = Array.new(3) { |index| { id: "sess_stuck#{index}", status: "active" } }
        # The confirming listing is cut off at the cap, so none of them is in it.
        filler = Array.new(100) { |index| { id: "sess_other#{index}", status: "revoked" } }
        listings(active: stuck, pending: [], active_after: [], pending_after: filler)
        stuck.each { |session| revoke_stub(session[:id], status: 500) }
        stub_request(:get, "#{sessions_url}/sess_stuck0").to_return(status: 200, body: { id: "sess_stuck0", status: "active" }.to_json)
        stub_request(:get, "#{sessions_url}/sess_stuck1").to_return(status: 200, body: { id: "sess_stuck1", status: "revoked" }.to_json)
        stub_request(:get, "#{sessions_url}/sess_stuck2").to_return(status: 503, body: "{}")

        result = described_class.new.end_live_sessions("user_reset")

        expect(result[:sessions].to_h { |session| [ session[:id], session[:result] ] })
          .to eq("sess_stuck0" => "still_live", "sess_stuck1" => "ended", "sess_stuck2" => "unknown")
        expect(result[:complete]).to be(false)
      end

      it "keeps going after one session can't be ended, and reports each one" do
        listings(active: [ { id: "sess_stuck", status: "active" }, { id: "sess_ok", status: "active" } ], pending: [],
          active_after: [ { id: "sess_stuck", status: "active" }, { id: "sess_new", status: "active" } ])
        revoke_stub("sess_stuck", status: 500)
        stub_request(:get, "#{sessions_url}/sess_stuck").to_return(status: 200, body: { id: "sess_stuck", status: "active" }.to_json)
        revoke_stub("sess_ok")

        result = described_class.new.end_live_sessions("user_reset")

        expect(a_request(:post, "#{sessions_url}/sess_ok/revoke")).to have_been_made.once
        expect(result[:sessions].to_h { |session| [ session[:id], session[:result] ] })
          .to eq("sess_stuck" => "still_live", "sess_ok" => "ended", "sess_new" => "still_live")
      end

      it "says unknown when the confirming listing fails, and nothing was tried when the first one does" do
        session_page("user_reset", [], status: "active").to_return(status: 200, body: [ { id: "sess_live" } ].to_json)
          .then.to_return(status: 503, body: "{}")
        session_page("user_reset", [], status: "pending").to_return(status: 200, body: "[]")
        revoke_stub("sess_live")
        expect(described_class.new.end_live_sessions("user_reset")[:sessions]).to eq(
          [ { id: "sess_live", status: nil, last_active_at: nil, result: "unknown" } ]
        )

        WebMock.reset!
        session_page("user_reset", [], status: "pending").to_return(status: 503, body: "{}")
        expect(described_class.new.end_live_sessions("user_reset")).to include(listed: false)
        expect(a_request(:post, %r{/revoke\z})).not_to have_been_made
      end

      it "drops sessions Clerk lists under status=pending that report another status, and keeps ones with none" do
        # Clerk's development instance lists every session for status=pending.
        listings(active: [], pending: [ { id: "sess_old", status: "revoked" }, { id: "sess_bare" } ])
        revoke_stub("sess_bare")

        expect(described_class.new.end_live_sessions("user_reset")[:sessions].pluck(:id)).to eq([ "sess_bare" ])
        expect(a_request(:post, "#{sessions_url}/sess_old/revoke")).not_to have_been_made
      end

      it "lists live sessions without ending any" do
        session_page("user_reset", [], status: "active").to_return(status: 200, body: [ { id: "sess_live", status: "active" } ].to_json)
        session_page("user_reset", [], status: "pending").to_return(status: 503, body: "{}")
        expect(described_class.new.list_live_sessions("user_reset")).to include(:error)

        WebMock.reset!
        session_page("user_reset", [], status: "active").to_return(status: 200, body: [ { id: "sess_live", status: "active" } ].to_json)
        session_page("user_reset", [], status: "pending").to_return(status: 200, body: "[]")
        expect(described_class.new.list_live_sessions("user_reset")).to eq(
          sessions: [ { id: "sess_live", status: "active", last_active_at: nil } ], complete: true
        )
        expect(a_request(:post, %r{/revoke\z})).not_to have_been_made
      end
    end

    it "stops at the page cap, revokes what it listed, logs loudly and reports failure" do
      stub_const("#{described_class}::SESSION_PAGE_CAP", 2)
      full = ->(prefix) { Array.new(100) { |index| { id: "sess_#{prefix}#{index}" } }.to_json }
      session_page("user_busy", []).to_return(status: 200, body: full.call("a"))
      session_page("user_busy", [], offset: 100).to_return(status: 200, body: full.call("b"))
      stub_request(:post, %r{\A#{sessions_url}/sess_[a-z0-9]+/revoke\z}).to_return(status: 200, body: "{}")
      allow(Rails.logger).to receive(:error)

      expect(described_class.new.revoke_user_sessions("user_busy")).to include(success: false, revoked: 200)
      expect(Rails.logger).to have_received(:error).with(/SESSION PAGE CAP HIT/)
    end

    it "reports failure when only the confirming pass hits the page cap" do
      stub_const("#{described_class}::SESSION_PAGE_CAP", 2)
      cutoff = Time.utc(2026, 11, 20, 12, 0, 0)
      later = (cutoff.to_f * 1000).to_i + 60_000
      full = ->(prefix) { Array.new(100) { |index| { id: "sess_#{prefix}#{index}", created_at: later } }.to_json }
      # The first pass lists one page and ends its one targeted session; the
      # confirming pass then finds more pages than the cap allows.
      session_page("user_busy", []).to_return(status: 200, body: [ { id: "sess_old", created_at: later - 120_000 } ].to_json)
        .then.to_return(status: 200, body: full.call("a"))
      session_page("user_busy", [], offset: 100).to_return(status: 200, body: full.call("b"))
      revoke = revoke_stub("sess_old")
      allow(Rails.logger).to receive(:error)

      expect(described_class.new.revoke_user_sessions("user_busy", created_before: cutoff))
        .to eq(success: false, error: "Too many Clerk sessions to confirm in one pass", revoked: 1)
      expect(revoke).to have_been_requested.once
      expect(Rails.logger).to have_received(:error).with(/SESSION PAGE CAP HIT/)
    end

    it "ends only sessions created at or before a cutoff, and any without a creation time" do
      cutoff = Time.utc(2026, 11, 20, 12, 0, 0)
      millis = (cutoff.to_f * 1000).to_i
      after = { id: "sess_after", created_at: millis + 60_000 }
      session_page("user_back", []).to_return(status: 200, body: [
        { id: "sess_before", created_at: millis - 1 }, { id: "sess_at", created_at: millis }, after, { id: "sess_unknown" }
      ].to_json).then.to_return(status: 200, body: [ after ].to_json)
      revoked = %w[sess_before sess_at sess_unknown].map { |id| revoke_stub(id) }
      kept = revoke_stub("sess_after")

      expect(described_class.new.revoke_user_sessions("user_back", created_before: cutoff)).to eq(success: true, revoked: 3)
      expect(revoked).to all(have_been_requested.once)
      expect(kept).not_to have_been_requested
    end
  end

  it "says whether a token's session is live and its subject's, and nil when Clerk can't say" do
    url = "https://api.clerk.com/v1/sessions"
    stub_request(:get, "#{url}/sess_live").to_return(status: 200, body: { id: "sess_live", user_id: "user_a", status: "active" }.to_json)
    stub_request(:get, "#{url}/sess_ended").to_return(status: 200, body: { id: "sess_ended", user_id: "user_a", status: "revoked" }.to_json)
    stub_request(:get, "#{url}/sess_gone").to_return(status: 404, body: "{}")
    stub_request(:get, "#{url}/sess_down").to_return(status: 503, body: "{}")
    stub_request(:get, "#{url}/sess_slow").to_timeout
    service = described_class.new

    expect(service.session_active_for?("sess_live", "user_a")).to be(true)
    expect(service.session_active_for?("sess_live", "user_b")).to be(false)
    expect(service.session_active_for?("sess_ended", "user_a")).to be(false)
    expect(service.session_active_for?("sess_gone", "user_a")).to be(false)
    expect(service.session_active_for?("sess_down", "user_a")).to be_nil
    expect(service.session_active_for?("sess_slow", "user_a")).to be_nil
    expect(service.session_active_for?("../users", "user_a")).to be(false)
    expect(service.session_active_for?(nil, "user_a")).to be(false)

    ENV["CLERK_SECRET_KEY"] = nil
    expect(described_class.new.session_active_for?("sess_live", "user_a")).to be_nil
  end

  it "reads one session by its ID, and nothing for a malformed ID" do
    stub_request(:get, "https://api.clerk.com/v1/sessions/sess_one")
      .to_return(status: 200, body: { id: "sess_one", user_id: "user_a", created_at: 1_700_000_000_000 }.to_json)
    expect(described_class.new.fetch_session("sess_one")).to include("user_id" => "user_a", "created_at" => 1_700_000_000_000)
    expect(described_class.new.fetch_session("../users")).to be_nil
  end

  it "finds Clerk users by address and deletes one, counting an already-deleted user as deleted" do
    stub_request(:get, "https://api.clerk.com/v1/users").with(query: { email_address: "new@example.test", limit: "100" })
      .to_return(status: 200, body: [ { id: "user_made" } ].to_json)
    expect(described_class.new.users_with_email("new@example.test")).to eq([ { "id" => "user_made" } ])

    stub_request(:delete, "https://api.clerk.com/v1/users/user_made").to_return(status: 200, body: "{}")
    stub_request(:delete, "https://api.clerk.com/v1/users/user_gone").to_return(status: 404, body: "{}")
    stub_request(:delete, "https://api.clerk.com/v1/users/user_stuck").to_return(status: 500, body: "{}")
    expect(described_class.new.delete_user("user_made", email: "new@example.test")).to eq(success: true)
    expect(described_class.new.delete_user("user_gone", email: "new@example.test")).to eq(success: true)
    expect(described_class.new.delete_user("user_stuck", email: "new@example.test")).to include(success: false)
  end

  it "reads the exact invitation ID from Clerk's list endpoint" do
    stub_request(:get, "https://api.clerk.com/v1/invitations")
      .with(query: { query: "inv_exact", limit: "10" }, headers: { "Authorization" => "Bearer sk_test_synthetic" })
      .to_return(status: 200, body: { data: [ { id: "inv_exact_other", status: "pending" },
        { id: "inv_exact", status: "accepted" } ] }.to_json)

    expect(described_class.new.invitation_status("inv_exact")).to eq("accepted")
  end

  it "finds revoked invitations using the revoked status filter" do
    endpoint = "https://api.clerk.com/v1/invitations"
    query = { query: "inv_closed", limit: "10" }
    stub_request(:get, endpoint).with(query: query).to_return(status: 200, body: "[]")
    stub_request(:get, endpoint).with(query: query.merge(status: "revoked"))
      .to_return(status: 200, body: [ { id: "inv_closed", status: "revoked" } ].to_json)

    expect(described_class.new.invitation_status("inv_closed")).to eq("revoked")
  end

  it "reports a definite no-match only after all filters answer successfully" do
    endpoint = "https://api.clerk.com/v1/invitations"
    query = { query: "inv_missing", limit: "10" }
    stub_request(:get, endpoint).with(query: query).to_return(status: 200, body: "[]")
    stub_request(:get, endpoint).with(query: query.merge(status: "revoked")).to_return(status: 200, body: '{"data":[]}')
    expired = stub_request(:get, endpoint).with(query: query.merge(status: "expired")).to_return(status: 200, body: "[]")

    expect(described_class.new.invitation_status("inv_missing")).to eq(:not_found)
    expect(expired).to have_been_requested
  end

  it "keeps a lookup failure distinct from a definite no-match" do
    endpoint = "https://api.clerk.com/v1/invitations"
    query = { query: "inv_unknown", limit: "10" }
    stub_request(:get, endpoint).with(query: query).to_return(status: 200, body: "[]")
    stub_request(:get, endpoint).with(query: query.merge(status: "revoked")).to_return(status: 200, body: "[]")
    stub_request(:get, endpoint).with(query: query.merge(status: "expired")).to_return(status: 503)

    expect(described_class.new.invitation_status("inv_unknown")).to be_nil
  end

  [ true, false ].each do |included_by_default|
    it "finds expired invitations when the default list #{included_by_default ? 'includes' : 'omits'} them" do
      endpoint = "https://api.clerk.com/v1/invitations"
      query = { query: "inv_expired", limit: "10" }
      expired = [ { id: "inv_expired", status: "expired" } ].to_json
      stub_request(:get, endpoint).with(query: query).to_return(status: 200, body: included_by_default ? expired : "[]")
      unless included_by_default
        stub_request(:get, endpoint).with(query: query.merge(status: "revoked")).to_return(status: 200, body: "[]")
        stub_request(:get, endpoint).with(query: query.merge(status: "expired")).to_return(status: 200, body: expired)
      end

      expect(described_class.new.invitation_status("inv_expired")).to eq("expired")
    end
  end

  it "checks every page of an ID query before declaring an invitation missing" do
    endpoint = "https://api.clerk.com/v1/invitations"
    query = { query: "inv_exact", limit: "10" }
    stub_request(:get, endpoint).with(query: query)
      .to_return(status: 200, body: { total_count: 11, data: Array.new(10) { |i| { id: "inv_exact#{i}" } } }.to_json)
    stub_request(:get, endpoint).with(query: query.merge(offset: "10"))
      .to_return(status: 200, body: { total_count: 11, data: [ { id: "inv_exact", status: "accepted" } ] }.to_json)

    expect(described_class.new.invitation_status("inv_exact")).to eq("accepted")
  end

  it "fails the lookup when more pages remain at the pagination cap" do
    endpoint = "https://api.clerk.com/v1/invitations"
    query = { query: "inv_exact", limit: "10" }
    page = { total_count: 101, data: Array.new(10) { |i| { id: "inv_exact#{i}" } } }.to_json
    requests = (0...100).step(10).map do |offset|
      page_query = offset.zero? ? query : query.merge(offset: offset.to_s)
      stub_request(:get, endpoint).with(query: page_query).to_return(status: 200, body: page)
    end

    expect(described_class.new.invitation_status("inv_exact")).to be_nil
    requests.each { |request| expect(request).to have_been_requested.once }
  end

  it "exposes verified addresses separately from the primary address and display name" do
    stub_request(:get, "https://api.clerk.com/v1/users/user_account")
      .to_return(status: 200, body: {
        id: "user_account", first_name: "Sample", last_name: "Recipient", primary_email_address_id: "id_primary",
        email_addresses: [
          { id: "id_primary", email_address: "unverified@example.test", verification: { status: "unverified" } },
          { id: "id_verified", email_address: "verified@example.test", verification: { status: "verified" } },
          { id: "id_missing", email_address: "missing@example.test", verification: nil }
        ]
      }.to_json)

    expect(described_class.new.recovery_account("user_account")).to eq(id: "user_account", name: "Sample Recipient",
      verified_emails: [ "verified@example.test" ], primary_email: "unverified@example.test")
  end

  it "requires the Clerk Backend API response to identify the requested subject" do
    stub_request(:get, "https://api.clerk.com/v1/users/user_requested")
      .to_return(status: 200, body: { id: "user_different" }.to_json)

    expect(described_class.new.fetch_user("user_requested")).to be_nil
  end

  describe "each Clerk call's total budget" do
    let(:listing_url) { "https://api.clerk.com/v1/sessions" }
    let(:query) { { user_id: "user_slow", status: "active", limit: "100" } }

    # Clerk answers a little at a time, each piece inside the socket read
    # timeout, for far longer than the call's budget.
    def trickling_listing
      stub_request(:get, listing_url).with(query: query).to_return do
        50.times { sleep(0.02) }
        { status: 200, body: "[]" }
      end
    end

    def elapsed
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end

    it "cuts a call that trickles in past its own budget off, and fails closed" do
      stub_const("ClerkInvitationService::REQUEST_BUDGET", 0.1.seconds)
      trickling_listing
      result = nil
      expect(elapsed { result = described_class.new.revoke_user_sessions("user_slow") }).to be < 0.5
      expect(result).to eq(success: false, error: "Could not list Clerk sessions")
    end

    it "cuts a call off at the pass deadline and ends the pass, rather than letting it run on" do
      trickling_listing
      expect(elapsed do
        expect do
          described_class.within_deadline(Time.current + 0.1.seconds) { described_class.new.revoke_user_sessions("user_slow") }
        end.to raise_error(described_class::DeadlineReached)
      end).to be < 0.5
    end

    it "refuses a response larger than the limit while it streams in" do
      stub_const("ClerkInvitationService::MAX_RESPONSE_BYTES", 64)
      big = Array.new(10) { |index| { id: "sess_big#{index}" } }.to_json
      stub_request(:get, listing_url).with(query: query).to_return(status: 200, body: big)
      expect(described_class.new.revoke_user_sessions("user_slow")).to eq(success: false, error: "Could not list Clerk sessions")

      stub_request(:post, "https://api.clerk.com/v1/invitations/inv_big/revoke").to_return(status: 400, body: big)
      expect(described_class.new.revoke_invitation("inv_big")).to include(success: false)

      # One that declares an oversized body is refused before any of it is read.
      stub_request(:get, "https://api.clerk.com/v1/users/user_big")
        .to_return(status: 200, body: { id: "user_big" }.to_json, headers: { "Content-Length" => "65" })
      expect(described_class.new.fetch_user("user_big")).to be_nil
    end

    it "still reads an ordinary answer in full" do
      page = [ { id: "sess_ok" } ]
      stub_request(:get, listing_url).with(query: query).to_return({ status: 200, body: page.to_json }, { status: 200, body: "[]" })
      stub_request(:post, "#{listing_url}/sess_ok/revoke").to_return(status: 200, body: "{}")
      expect(described_class.new.revoke_user_sessions("user_slow")).to eq(success: true, revoked: 1)
    end
  end

  describe "#create_invitation logging" do
    let(:address) { "reviewer+manager@demo-mail.example" }
    let(:logged) { [] }

    before do
      allow(StagingOutboundPolicy).to receive(:clerk_target!)
      allow(Rails.logger).to receive(:info) { |line| logged << line }
      allow(Rails.logger).to receive(:error) { |line| logged << line }
    end

    it "logs the domain, never the address, on success" do
      stub_request(:post, "https://api.clerk.com/v1/invitations").to_return(status: 200, body: { id: "inv_1", status: "pending" }.to_json)
      expect(described_class.new.create_invitation(email: address)).to include(success: true, invitation_id: "inv_1")
      expect(logged.join).to include("***@demo-mail.example")
      expect(logged.join).not_to include("reviewer")
    end

    it "logs a stable code instead of Clerk's text on failure, and returns the code" do
      body = { errors: [ { code: "form_identifier_exists", long_message: "#{address} is taken" } ] }
      stub_request(:post, "https://api.clerk.com/v1/invitations").to_return(status: 422, body: body.to_json)
      result = described_class.new.create_invitation(email: address)
      expect(result).to include(success: false, status_code: 422, error_code: "form_identifier_exists")
      expect(logged.join).to include("code=form_identifier_exists")
      expect(logged.join).not_to include("reviewer")
    end
  end

  describe "staging outbound policy pre-authorization" do
    let!(:tester) { create(:user, email: "tester@example.test", clerk_id: "user_tester", clerk_invitation_id: "inv_tester") }

    around do |example|
      saved = ENV.to_h
      ENV["DEPLOYMENT_ENV"] = "staging"
      ENV["STAGING_TESTER_BINDINGS"] = [ { user_id: tester.id, email: tester.email, clerk_subject: tester.clerk_id } ].to_json
      ENV["STAGING_INTEGRATION_HOSTS"] = "aire-staging.example.test"
      ENV["PRODUCTION_INTEGRATION_HOSTS"] = "aire.example.test"
      ENV["STAGING_STORAGE_BUCKET"] = "synthetic-staging-bucket"
      ENV["PRODUCTION_STORAGE_BUCKET"] = "synthetic-live-bucket"
      ENV["AWS_S3_BUCKET"] = "synthetic-staging-bucket"
      ENV["AWS_ACCOUNT_ID"] = "111122223333"
      ENV["AWS_REGION"] = "us-east-1"
      ENV["STAGING_STORAGE_ACCOUNT_ID"] = "111122223333"
      ENV["PRODUCTION_STORAGE_ACCOUNT_ID"] = "999988887777"
      ENV["STAGING_STORAGE_ENDPOINT"] = "https://s3.us-east-1.amazonaws.com"
      ENV["PRODUCTION_STORAGE_ENDPOINT"] = "https://s3.us-west-2.amazonaws.com"
      ENV["STAGING_STORAGE_REGION"] = "us-east-1"
      ENV["AWS_ACCESS_KEY_ID"] = "synthetic-staging-key"
      ENV["AWS_SECRET_ACCESS_KEY"] = "synthetic-only"
      ENV["STAGING_STORAGE_ACCESS_KEY_SHA256"] = Digest::SHA256.hexdigest("synthetic-staging-key")
      ENV["PRODUCTION_STORAGE_ACCESS_KEY_SHA256"] = Digest::SHA256.hexdigest("synthetic-live-key")
      example.run
    ensure
      ENV.replace(saved)
    end

    it "runs staging policy DB lookups before Timeout.timeout so no SQL runs inside the timed block" do
      queries_inside_timeout = []
      guard_calls_inside_timeout = 0

      allow(Timeout).to receive(:timeout).and_wrap_original do |original, *args, &block|
        sql_callback = ->(*, payload) { queries_inside_timeout << payload[:sql] unless payload[:name] == "SCHEMA" }
        ActiveSupport::Notifications.subscribed(sql_callback, "sql.active_record") do
          original.call(*args, &block)
        end
      end

      http = Net::HTTP.new("api.clerk.com", 443)
      http.use_ssl = true
      allow(Net::HTTP).to receive(:new).with("api.clerk.com", 443).and_return(http)
      allow(http).to receive(:request) do |outbound, &response_block|
        # Exercise the same guard call StagingHttpGuard makes inside Timeout.timeout.
        guard_calls_inside_timeout += 1
        expect(StagingOutboundPolicy.http_request!(http, outbound)).to be(true)

        body_text = outbound.method == "GET" ? [ { id: "inv_tester", status: "pending" } ].to_json : "{}"
        response = Net::HTTPOK.new("1.1", "200", "OK")
        allow(response).to receive(:read_body) do |dest = nil|
          if dest
            dest << body_text
            response.instance_variable_set(:@body, dest)
            response.instance_variable_set(:@read, true)
          end
          body_text
        end
        response_block&.call(response)
        response
      end

      expect(described_class.new.invitation_status("inv_tester")).to eq("pending")
      expect(described_class.new.revoke_invitation("inv_tester")).to eq(success: true)
      expect(guard_calls_inside_timeout).to eq(2)
      expect(queries_inside_timeout).to be_empty
    end

    it "still blocks unauthorized Clerk requests before entering Timeout.timeout and scopes pre-authorization strictly" do
      expect(Timeout).not_to receive(:timeout)
      expect { described_class.new.invitation_status("inv_other") }.to raise_error(StagingOutboundPolicy::Blocked)

      http = Net::HTTP.new("api.clerk.com", 443)
      http.use_ssl = true
      req = Net::HTTP::Post.new("/v1/invitations")
      req.body = { email_address: tester.email }.to_json
      other_req = Net::HTTP::Post.new("/v1/invitations")
      other_req.body = { email_address: tester.email }.to_json

      StagingOutboundPolicy.with_preauthorized_clerk_request(req) do
        expect(StagingOutboundPolicy.http_request!(http, req)).to be(true)
        # Another request object with the same path/body is not covered by the token.
        expect(StagingOutboundPolicy.preauthorized_clerk_request?(other_req, env: ENV)).to be(false)
        # Body override argument cannot smuggle a non-tester payload.
        expect(StagingOutboundPolicy.preauthorized_clerk_request?(req, env: ENV,
          body: { email_address: "outsider@example.test" }.to_json)).to be(false)
        # Mutated body on the same request object falls back to full validation and blocks.
        req.body = { email_address: "outsider@example.test" }.to_json
        expect { StagingOutboundPolicy.http_request!(http, req) }.to raise_error(StagingOutboundPolicy::Blocked)
      end

      # Pre-authorization expires once the block exits.
      req.body = { email_address: tester.email }.to_json
      expect(StagingOutboundPolicy.preauthorized_clerk_request?(req, env: ENV)).to be(false)
    end
  end
end
