# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "json"
require "openssl"
require "open3"
require "tmpdir"

# The nightly backup script, run for real with a stand-in database and bucket.
# openssl is the real one, so the encrypted file is opened and compared.
RSpec.describe "ops/database-backup/backup.sh" do
  let(:script) { File.expand_path("../../../ops/database-backup/backup.sh", __dir__) }
  let(:dir) { Dir.mktmpdir("database-backup-spec") }
  let(:dump) { "PGDMP#{"made-up row\n" * 2_000}" }
  let(:tables) { 300 }

  before do
    system("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "#{dir}/key.pem", "-out", "#{dir}/cert.pem",
      "-days", "2", "-subj", "/CN=spec", out: File::NULL, err: File::NULL, exception: true)
    File.binwrite("#{dir}/dump", dump)
    Dir.mkdir("#{dir}/bin")
    Dir.mkdir("#{dir}/tmp")
    tool("pg_dump", "echo \"$PGOPTIONS\" > #{dir}/pgoptions; echo \"$*\" > #{dir}/pg-args; echo \"$PGPASSWORD\" > #{dir}/pg-password; cat #{dir}/dump; exit ${FAKE_DUMP_EXIT:-0}")
    # Like the real one, it stops reading after the table of contents.
    tool("pg_restore", "head -c 100 >/dev/null; for i in $(seq 1 #{tables}); do echo \"$i; 0 1 TABLE DATA public t$i owner\"; done")
    tool("curl", <<~SH)
      echo "$*" >> #{dir}/curl-args; cat >> #{dir}/curl-config
      up=""; out=""
      while [ $# -gt 0 ]; do case "$1" in --upload-file) up="$2"; shift;; --output) out="$2"; shift;; esac; shift; done
      if [ -n "$up" ]; then [ -z "$FAKE_UPLOAD_FAILS" ] || exit 22; cp "$up" #{dir}/stored
      else cp #{dir}/stored "$out"; [ -z "$FAKE_READBACK_DIFFERS" ] || echo x >> "$out"; fi
    SH
  end

  after { FileUtils.remove_entry(dir) }

  def tool(name, body)
    File.write("#{dir}/bin/#{name}", "#!/usr/bin/env bash\n#{body}\n")
    File.chmod(0o755, "#{dir}/bin/#{name}")
  end

  def run(extra = {})
    env = {
      "PATH" => "#{dir}/bin:#{ENV.fetch("PATH")}", "TMPDIR" => "#{dir}/tmp", "DATABASE_BACKUP_CERT" => "#{dir}/cert.pem",
      "MIGRATION_DATABASE_URL" => "postgres://owner:db-pass%40word@direct.example/db", "DATABASE_BACKUP_MIN_BYTES" => "1000",
      "BACKUP_S3_BUCKET" => "bucket", "BACKUP_S3_REGION" => "us-west-2", "BACKUP_S3_ACCESS_KEY_ID" => "key-id",
      "BACKUP_S3_SECRET_ACCESS_KEY" => "key-secret", "DEPLOYMENT_ENV" => nil
    }.merge(extra)
    out, err, status = Open3.capture3(env, "bash", script)
    [ JSON.parse([ out, err ].join.lines.last), status.success?, out + err ]
  end

  it "stores a copy that only the private key opens, and it's the whole dump" do
    report, ok, printed = run

    expect(ok).to be(true), printed
    expect(report).to include("status" => "succeeded", "tables" => 300, "dump_bytes" => dump.bytesize,
      "sha256" => Digest::SHA256.file("#{dir}/stored").hexdigest)
    expect(report["key"]).to match(%r{\Adb-nightly/\d{4}/\d{2}/neondb-\d{8}T\d{6}Z\.dump\.cms\z})
    expect(File.binread("#{dir}/stored")).not_to include("made-up row")
    opened, status = Open3.capture2("openssl", "cms", "-decrypt", "-binary", "-inform", "DER", "-in", "#{dir}/stored", "-inkey", "#{dir}/key.pem", binmode: true)
    expect(status).to be_success
    expect(opened).to eq(dump)
  end

  it "reads only, leaves nothing behind, and keeps secrets out of its output and command lines" do
    _report, _ok, printed = run

    expect(File.read("#{dir}/pgoptions")).to include("default_transaction_read_only=on")
    expect(Dir.children("#{dir}/tmp")).to be_empty
    expect(printed).not_to match(/db-pass|key-secret|direct\.example/)
    expect(File.read("#{dir}/pg-args")).not_to include("db-pass")
    expect(File.read("#{dir}/pg-password").strip).to eq("db-pass@word")
    expect(File.read("#{dir}/curl-args")).not_to match(/key-secret|key-id/)
    expect(File.read("#{dir}/curl-config")).to include("key-id:key-secret")
  end

  it "says only why when the database can't be reached" do
    tool("pg_dump", "echo 'connection refused' >&2; exit 1")

    5.times do
      report, ok, printed = run
      expect(ok).to be(false)
      expect(report).to include("reason" => "dump_or_encrypt_failed")
      expect(printed.lines.size).to eq(1), printed
      expect(Dir.children("#{dir}/tmp")).to be_empty
    end
  end

  it "passes on a password exactly as it is, whatever is in it" do
    run("MIGRATION_DATABASE_URL" => 'postgresql://owner:a\\nb:c+%25%5Cd@direct.example/db')

    expect(File.read("#{dir}/pg-password").chomp).to eq('a\\nb:c+%\\d')
    expect(File.read("#{dir}/pg-args")).to include("--dbname=postgresql://owner@direct.example/db")
  end

  {
    "the dump stops partway" => [ { "FAKE_DUMP_EXIT" => "1" }, "dump_or_encrypt_failed" ],
    "the dump is too small" => [ { "DATABASE_BACKUP_MIN_BYTES" => "99999999" }, "too_small" ],
    "the dump has too few tables" => [ { "DATABASE_BACKUP_MIN_TABLES" => "301" }, "too_few_tables" ],
    "the upload fails" => [ { "FAKE_UPLOAD_FAILS" => "1" }, "upload_failed" ],
    "what was stored differs" => [ { "FAKE_READBACK_DIFFERS" => "1" }, "read_back_mismatch" ],
    "the address is the pooled one" => [ { "MIGRATION_DATABASE_URL" => "postgres://o:p@ep-x-pooler.example/db" }, "pooled_database_address" ],
    "the address has no password" => [ { "MIGRATION_DATABASE_URL" => "postgres://owner@direct.example/db" }, "database_address_unexpected" ],
    "it isn't production" => [ { "DEPLOYMENT_ENV" => "staging" }, "not_production" ],
    "a setting is missing" => [ { "BACKUP_S3_BUCKET" => "" }, "missing_BACKUP_S3_BUCKET" ],
    "the certificate is unreadable" => [ { "DATABASE_BACKUP_CERT" => "/nonexistent" }, "certificate_unusable" ]
  }.each do |case_name, (extra, reason)|
    it "fails loudly when #{case_name}" do
      report, ok, = run(extra)

      expect(ok).to be(false)
      expect(report).to include("status" => "failed", "reason" => reason)
      expect(Dir.children("#{dir}/tmp")).to be_empty
    end
  end

  it "refuses an encrypted file that openssl can't read back" do
    openssl = ENV.fetch("PATH").split(":").map { |folder| File.join(folder, "openssl") }.find { |path| File.executable?(path) }
    tool("openssl", <<~SH)
      case "$*" in
        *-encrypt*) cat >/dev/null; while [ "$1" != -out ]; do shift; done; echo junk > "$2" ;;
        *) exec #{openssl} "$@" ;;
      esac
    SH

    report, ok, = run

    expect(ok).to be(false)
    expect(report).to include("reason" => "encrypted_file_unreadable")
    expect(File).not_to exist("#{dir}/stored")
  end

  it "ships a certificate that is good for years" do
    cert = OpenSSL::X509::Certificate.new(File.read(File.expand_path("../recipient-cert.pem", script)))

    expect(cert.public_key.n.num_bits).to be >= 4096
    expect(cert.not_after).to be > Time.now + (5 * 365 * 24 * 3600)
  end
end
