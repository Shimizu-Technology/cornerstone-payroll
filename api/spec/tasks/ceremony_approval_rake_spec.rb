# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "electronic signing wording tasks" do
  include W9SpecHelpers
  include DemoCompanyHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Example Grill") }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:env_keys) { %w[VERSION COMPANY_ID KIND ACTOR CONFIRM APPROVAL_REFERENCE IN_HOUSE_POSITION_REFERENCE OPENS_FOR_COMPANY_IDS] }

  before { Rails.application.load_tasks unless Rake::Task.task_defined?("w9_ceremony:approve") }

  around do |example|
    saved = env_keys.index_with { |key| ENV[key] }
    env_keys.each { |key| ENV.delete(key) }
    travel_to(Time.utc(2026, 12, 20, 5)) { example.run }
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  # [stdout, stderr, whether it aborted]
  def run_task(name, **settings)
    env_keys.each { |key| ENV.delete(key) }
    settings.each { |key, value| ENV[key.to_s] = value.to_s }
    Rake::Task[name].reenable
    out, err = StringIO.new, StringIO.new
    aborted = false
    original = [ $stdout, $stderr ]
    $stdout, $stderr = out, err
    begin
      Rake::Task[name].invoke
    rescue SystemExit
      aborted = true
    ensure
      $stdout, $stderr = original
    end
    [ out.string, err.string, aborted ]
  end

  describe FinalizedSigningText do
    it "matches every pinned digest, and refuses wording that drifted or was never finalized" do
      described_class::W4_VERSIONS.each_key { |version| expect(described_class.w4!(version).digest).to eq(described_class.w4!(version).sha256) }
      expect(described_class.w9!("2024-03-final-2026-12-20").digest).to eq("edeba931388506582acc79fe740a83e7aa971ceff94770a962071cc83d3f7c75")

      entry = described_class.w9!("2024-03-final-2026-12-20")
      expect { described_class.fetch!({ entry.version => entry.with(program_notice: "Edited") }, entry.version) }.to raise_error(described_class::PinMismatch)
      expect { described_class.w9!("2024-03-draft-1") }.to raise_error(described_class::Unknown)
    end

    it "matches the published documents" do
      texts = described_class::W4_TEXTS.values.to_h { |wording| [ wording[:source], wording[:text] ] }
      entry = described_class::W9_VERSIONS.values.first
      texts[entry.source] = entry.program_notice
      paths = texts.keys.to_h { |source| [ source, Rails.root.join("..", source) ] }
      skip "docs/legal/final isn't in this checkout" unless paths.values.all?(&:exist?)

      paths.each { |source, path| expect(path.read[/```text\n(.*?)\n```/m, 1]).to eq(texts.fetch(source)) }
    end
  end

  describe "w9_ceremony:approve" do
    let(:version) { "2024-03-final-2026-12-20" }
    let(:confirm) { { VERSION: version, ACTOR: "Release operator", CONFIRM: version } }

    it "previews exactly what it would record and writes nothing" do
      out, _, aborted = run_task("w9_ceremony:approve", VERSION: version)
      expect(aborted).to be(false)
      expect(out).to include("Database: #{ActiveRecord::Base.connection.current_database} on", version, FinalizedSigningText.w9!(version).sha256,
        "in-house position (DRT not confirmed)", FinalizedSigningText.w9!(version).program_notice, "DRY RUN: nothing was written")
      expect(W9CeremonyVersion.count).to eq(0)
      expect(AuditLog.where(action: "w9_ceremony#approved")).to be_empty
    end

    it "prints the server and port, falling back to PGHOST and PGPORT" do
      config = ActiveRecord::Base.connection_db_config
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("PGHOST").and_return("db.example.test")
      allow(ENV).to receive(:[]).with("PGPORT").and_return("6543")
      { { host: "127.0.0.1", port: 5432 } => "127.0.0.1 5432", {} => "db.example.test 6543" }.each do |settings, server|
        allow(config).to receive(:configuration_hash).and_return(config.configuration_hash.except(:host, :port).merge(settings))
        expect { CeremonyApprovalTask.print_target }.to output(/ on #{Regexp.escape(server)} \(test\)/).to_stdout
      end
    end

    it "records the row and its audit entry once, and opens a switched-on real company" do
      out, = run_task("w9_ceremony:approve", **confirm)
      expect(out).to include("Recorded #{version}", "Wording in use now: #{version}.")
      row = W9CeremonyVersion.find_by!(version: version)
      expect(row).to have_attributes(status: "approved", digest: FinalizedSigningText.w9!(version).sha256, in_house_position?: true,
        drt_confirmed_at: nil, drt_confirmation_reference: nil, in_house_position_reference: FinalizedSigningText::POSITION_REFERENCE)
      expect(row.usable_for_company?(company)).to be(true)
      log = AuditLog.find_by!(action: "w9_ceremony#approved")
      expect(log).to have_attributes(record_id: row.id, company_id: nil, actor_type: "operator", actor_name: "Release operator")
      expect(log.metadata).to include("digest" => row.digest, "drt_confirmed" => false)

      [ confirm, { VERSION: version } ].each do |settings|
        out, _, aborted = run_task("w9_ceremony:approve", **settings)
        expect(aborted).to be(false)
        expect(out).to include("Already recorded as row #{row.id}")
      end
      expect([ W9CeremonyVersion.count, AuditLog.where(action: "w9_ceremony#approved").count ]).to eq([ 1, 1 ])
    end

    it "refuses a missing or unknown version, a wrong confirmation and a missing actor" do
      [ [ {}, /Missing VERSION/ ], [ { VERSION: "2024-03-draft-1" }, /Unknown VERSION/ ],
        [ confirm.merge(CONFIRM: "yes"), /CONFIRM must be exactly/ ], [ confirm.except(:ACTOR), /Set ACTOR/ ] ].each do |settings, message|
        _, err, aborted = run_task("w9_ceremony:approve", **settings)
        expect(aborted).to be(true)
        expect(err).to match(message)
      end
      expect(W9CeremonyVersion.count).to eq(0)
    end

    it "refuses a certification that isn't the official form's" do
      edition = W9FormEdition.current
      allow(W9FormEdition).to receive(:fetch).with("2024-03").and_return(edition.with(certification_text: "Another revision"))
      _, err, aborted = run_task("w9_ceremony:approve", **confirm)
      expect(aborted).to be(true)
      expect(err).to include("doesn't match Form W-9 (2024-03) Part II")
      expect(W9CeremonyVersion.count).to eq(0)
    end

    it "won't open signing for a real company already switched on unless that company is named" do
      enable_w9_digital!(company, admin)
      out, err, aborted = run_task("w9_ceremony:approve", **confirm)
      expect(aborted).to be(true)
      expect(out).to include("#{company.id} Example Grill")
      expect(err).to include("already on for real companies [#{company.id}]")
      expect(W9CeremonyVersion.count).to eq(0)

      _, _, aborted = run_task("w9_ceremony:approve", **confirm, OPENS_FOR_COMPANY_IDS: company.id)
      expect(aborted).to be(false)
      expect(AuditLog.find_by!(action: "w9_ceremony#approved").metadata).to include("opens_for_company_ids" => [ company.id ])
    end

    it "refuses to reuse a version recorded without the position" do
      create_in_house_w9_ceremony!(version: version, in_house_position_at: nil, in_house_position_reference: nil)
      _, err, aborted = run_task("w9_ceremony:approve", **confirm)
      expect(aborted).to be(true)
      expect(err).to include("already recorded with different wording or approval")
    end
  end

  describe "w4_ceremony:approve" do
    let(:version) { "self-service-2026-final-2026-12-20" }
    let(:preview) { { COMPANY_ID: company.id, KIND: "self_service", VERSION: version } }
    let(:confirm) { preview.merge(ACTOR: "Release operator", CONFIRM: "Example Grill") }

    it "previews the wording and go-live checks and writes nothing" do
      out, _, aborted = run_task("w4_ceremony:approve", **preview)
      expect(aborted).to be(false)
      expect(out).to include("Company: #{company.id} Example Grill", FinalizedSigningText.w4!(version).text,
        FinalizedSigningText.w4!(version).sha256, "DRY RUN: nothing was written", "failed: Guam DRT answer or in-house position")
      expect(W4CeremonyVersion.count).to eq(0)
    end

    it "records one company's row and audit entry once, for either signing mode" do
      other = create(:company, organization: company.organization)
      { "self_service" => version, "assisted_in_person" => "assisted-in-person-2026-final-2026-12-20" }.each do |kind, wording|
        settings = confirm.merge(KIND: kind, VERSION: wording)
        expect(run_task("w4_ceremony:approve", **settings).first).to include("Recorded #{wording}")
        expect(run_task("w4_ceremony:approve", **settings).first).to include("Already recorded")
        row = W4CeremonyVersion.find_by!(company: company, version: wording)
        expect(row).to have_attributes(status: "approved", ceremony_kind: kind, digest: FinalizedSigningText.w4!(wording).sha256)
        expect(AuditLog.where(action: "w4_ceremony#approved", company_id: company.id, record_id: row.id).count).to eq(1)
        expect(W4CeremonyVersion.readiness_for(company: company, kind: kind)).to have_attributes(ready: true, status: :approved)
        expect(W4CeremonyVersion.readiness_for(company: other, kind: kind).ready).to be(false)
      end
    end

    it "refuses the wrong company name, kind, year or a demo company" do
      demo = create_demo_company(organization: company.organization)
      [ [ confirm.merge(CONFIRM: "Another Grill"), /CONFIRM must be exactly/ ],
        [ confirm.merge(KIND: "assisted_in_person"), /is self_service wording/ ],
        [ confirm.merge(VERSION: "self-service-2027-final-2026-12-20"), /No final 2027 Form W-4/ ],
        [ confirm.merge(COMPANY_ID: 0), /No company/ ],
        [ confirm.merge(COMPANY_ID: demo.id, CONFIRM: demo.name), /Demo and practice companies/ ] ].each do |settings, message|
        _, err, aborted = run_task("w4_ceremony:approve", **settings)
        expect(aborted).to be(true)
        expect(err).to match(message)
      end
      expect(W4CeremonyVersion.count).to eq(0)
    end
  end
end
