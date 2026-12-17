# frozen_string_literal: true

require "rails_helper"
require "open3"

# ops/local-prod/validated_env.py asks Rails (rails_probe.rb) what a process
# would connect to before launching it. These run that probe for real, with
# the file checks bypassed, to show the probe alone refuses the cases where
# Rails resolves something other than what an env file seems to say.
RSpec.describe "ops/local-prod/rails_probe.rb" do
  let(:lp_dir) { Rails.root.parent.join("ops/local-prod") }
  let(:owner) { "postgres://cornerstone_owner:pw@127.0.0.1:55432/cornerstone_payroll" }
  let(:runtime) { "postgres://payroll_app:pw@127.0.0.1:55432/cornerstone_payroll" }
  let(:base) do
    {
      "RAILS_ENV" => "production", "DEPLOYMENT_ENV" => "local",
      "DATABASE_URL" => owner, "CACHE_DATABASE_URL" => owner, "QUEUE_DATABASE_URL" => owner, "CABLE_DATABASE_URL" => owner,
      "RLS_DATABASE_URL" => runtime
    }
  end
  let(:maint) { base.merge("MIGRATION_DATABASE_URL" => owner, "RLS_CONTEXT_GUARD_MODE" => "off") }
  let(:staff) { base.merge("RLS_CONTEXT_GUARD_MODE" => "raise", "PORT" => "3110") }

  # Runs validated_env.probe for a profile: expected from `values`, Rails run
  # under exactly the environment built from `env_values`.
  def probe(profile, values, env_values)
    harness = <<~PY
      import json, sys
      sys.path.insert(0, sys.argv[1])
      import validated_env as v
      profile, values, env_values, ruby_bin = sys.argv[2], json.loads(sys.argv[3]), json.loads(sys.argv[4]), sys.argv[5]
      v.probe(profile, values, v.environment(env_values, ruby_bin), None)
      print("probe ok")
    PY
    Open3.capture2e("python3", "-I", "-c", harness, lp_dir.to_s, profile, values.to_json, env_values.to_json, RbConfig::CONFIG["bindir"],
      chdir: Rails.root.to_s)
  end

  it "accepts the generated maint and staff settings, without connecting" do
    expect(probe("maint", maint, maint)).to match([ /probe ok/, satisfy(&:success?) ])
    expect(probe("staff", staff, staff)).to match([ /probe ok/, satisfy(&:success?) ])
  end

  # A stand-in launcher: starts the real probe the way validated_env.py does
  # (its own session, LOCAL_PROD_PROBE_PARENT naming the launcher), prints the
  # probe's pid, then waits to be killed. The probe writes `ready` once its
  # watchdog thread is polling.
  def with_probe_launcher(env_values, output, ready)
    launcher = <<~PY
      import json, os, subprocess, sys, time
      env = json.loads(sys.argv[1])
      env.update({"HOME": os.environ["HOME"], "PATH": sys.argv[2] + ":/usr/bin:/bin", "LOCAL_PROD_PROBE_PARENT": str(os.getpid()),
                  "LOCAL_PROD_PROBE_READY": sys.argv[5]})
      child = subprocess.Popen(["bundle", "exec", "ruby", sys.argv[3]], env=env, stdout=open(sys.argv[4], "w"),
                               stderr=subprocess.DEVNULL, start_new_session=True)
      print(child.pid, flush=True)
      time.sleep(60)
    PY
    IO.popen([ "python3", "-I", "-c", launcher, env_values.to_json, RbConfig::CONFIG["bindir"], lp_dir.join("rails_probe.rb").to_s,
      output, ready ], chdir: Rails.root.to_s) do |io|
      yield io.pid, Integer(io.gets)
    ensure
      Process.kill("KILL", io.pid) rescue Errno::ESRCH # rubocop:disable Style/RescueModifier
    end
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  it "exits within a second when its launcher is killed with SIGKILL, and never reports" do
    Dir.mktmpdir("probe-orphan") do |dir|
      output, ready = File.join(dir, "probe.out"), File.join(dir, "probe.ready")
      with_probe_launcher(maint, output, ready) do |launcher_pid, probe_pid|
        # However long Bundler takes, signal only once the watchdog is polling.
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
        sleep 0.05 until File.exist?(ready) || !alive?(probe_pid) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        expect(File.exist?(ready)).to be(true), "the probe (#{probe_pid}) never reported its watchdog ready"
        expect(alive?(probe_pid)).to be(true)
        Process.kill("KILL", launcher_pid)
        gone_at = (1..20).find { sleep 0.05; !alive?(probe_pid) }
        expect(gone_at).not_to be_nil, "the probe (#{probe_pid}) was still running 1s after its launcher was killed"
      end
      # An orphaned probe that kept going would print its report a moment later.
      sleep 3
      expect(File.read(output)).not_to include("LOCAL_PROD_PROBE")
    end
  end

  it "refuses RAILS_ENV=test, which Rails resolves to the test database" do
    output, status = probe("maint", maint, maint.merge("RAILS_ENV" => "test"))
    expect(status).not_to be_success
    expect(output).to include("Rails resolves the maint settings to").and include('"rails_env": "test"')
  end

  it "refuses a staff file without its guard setting, which Rails resolves to the owner role" do
    output, status = probe("staff", staff, staff.except("RLS_CONTEXT_GUARD_MODE"))
    expect(status).not_to be_success
    expect(output).to include("Rails resolves the staff settings to").and include('"username": "cornerstone_owner"')
  end

  it "refuses //cornerstone_payroll, which Rails resolves to the database /cornerstone_payroll" do
    double_slash = owner.sub("55432/", "55432//")
    output, status = probe("maint", maint, maint.merge("DATABASE_URL" => double_slash))
    expect(status).not_to be_success
    expect(output).to include('"database": "/cornerstone_payroll"')
  end
end
