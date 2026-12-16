# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require "rbconfig"
require "socket"
require "timeout"

class LocalCertificationRuntimeTest < Minitest::Test
  RUNTIME = File.expand_path("runtime.sh", __dir__)
  # The drill's shebang; on macOS this is bash 3.2.
  BASH = File.exist?("/bin/bash") ? "/bin/bash" : "bash"

  def setup
    @directory = Dir.mktmpdir("certification-runtime-test.")
    @calls = File.join(@directory, "calls")
    @servers = []
    fake = File.join(@directory, "dev-lifecycle")
    File.write(fake, <<~SH)
      #!/bin/bash
      echo "$*" >> "#{@calls}"
      exit "${FAKE_CLAIM_STATUS:-0}"
    SH
    File.chmod(0o700, fake)
  end

  def teardown
    @servers.each do |pid|
      Process.kill("KILL", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    FileUtils.remove_entry(@directory)
  end

  def run_bash(script, environment)
    Open3.capture3({ "PATH" => "#{@directory}:#{ENV.fetch('PATH')}" }.merge(environment),
      BASH, "-c", %(set -euo pipefail; source "#{RUNTIME}"; #{script}))
  end

  def calls
    File.exist?(@calls) ? File.read(@calls) : ""
  end

  # Distinct free ports: every reservation stays open until all are taken, so
  # two allocations can never return the same port.
  def free_ports(count)
    reservations = Array.new(count) { TCPServer.new("127.0.0.1", 0) }
    reservations.map { |server| server.addr[1] }
  ensure
    reservations&.each(&:close)
  end

  # A fake server whose own PID listens on PORT, optionally only after a
  # claim for another PID has been recorded.
  def start_server(port, after_claim_of: nil)
    code = <<~RUBY
      require "socket"
      sleep 0.05 until #{after_claim_of.nil?} || (File.exist?(#{@calls.dump}) && File.read(#{@calls.dump}).include?("claim process #{after_claim_of} "))
      server = TCPServer.new("127.0.0.1", #{port})
      sleep
    RUBY
    Process.spawn(RbConfig.ruby, "-e", code, %i[out err] => File::NULL).tap { |pid| @servers << pid }
  end

  def claim_one
    run_bash(%(certification_claim_server 4242 "Synthetic server" || { echo refused >&2; exit 9; }; echo continued), yield)
  end

  def test_without_a_session_nothing_is_claimed_and_the_run_continues
    output, _error, status = claim_one { { "DEV_LIFECYCLE_SESSION_ID" => "", "FAKE_CLAIM_STATUS" => "1" } }
    assert status.success?
    assert_equal "continued\n", output
    assert_empty calls
  end

  def test_with_a_session_the_server_is_claimed_in_that_session
    output, _error, status = claim_one { { "DEV_LIFECYCLE_SESSION_ID" => "session-1" } }
    assert status.success?
    assert_equal "continued\n", output
    assert_equal "claim process 4242 --session session-1 --reason Synthetic server\n", calls
  end

  def test_with_a_session_a_refused_claim_stops_the_run
    output, error, status = claim_one { { "DEV_LIFECYCLE_SESSION_ID" => "session-1", "FAKE_CLAIM_STATUS" => "1" } }
    assert_equal 9, status.exitstatus
    assert_includes error, "refused"
    refute_includes output, "continued"
  end

  def test_each_server_is_claimed_as_soon_as_it_listens
    first_port, second_port = free_ports(2)
    first = start_server(first_port)
    # The second server listens only once the first is claimed, so waiting
    # for both servers before claiming either one would time out here.
    second = start_server(second_port, after_claim_of: first)
    _output, error, status = run_bash(
      %(certification_claim_listening_servers #{first} #{first_port} "First server" #{second} #{second_port} "Second server"),
      "DEV_LIFECYCLE_SESSION_ID" => "session-1", "CERTIFICATION_LISTEN_ATTEMPTS" => "80"
    )
    assert status.success?, error
    assert_equal [
      "claim process #{first} --session session-1 --reason First server",
      "claim process #{second} --session session-1 --reason Second server"
    ], calls.lines.map(&:chomp)
  end

  def test_a_server_that_exits_before_listening_stops_the_run
    exited = Process.spawn(RbConfig.ruby, "-e", "exit 1")
    Process.wait(exited)
    _output, error, status = run_bash(%(certification_claim_listening_servers #{exited} #{free_ports(1).first} "Exited server"),
      "DEV_LIFECYCLE_SESSION_ID" => "session-1")
    refute status.success?
    assert_includes error, "exited before listening"
    assert_empty calls
  end

  def test_a_refused_listening_claim_stops_the_run
    port = free_ports(1).first
    server = start_server(port)
    _output, error, status = run_bash(%(certification_claim_listening_servers #{server} #{port} "Refused server"),
      "DEV_LIFECYCLE_SESSION_ID" => "session-1", "FAKE_CLAIM_STATUS" => "1", "CERTIFICATION_LISTEN_ATTEMPTS" => "80")
    refute status.success?
    assert_includes error, "dev-lifecycle refused to record PID #{server}"
  end

  def identity(pid, field)
    Open3.capture2("ps", "-o", "#{field}=", "-p", pid.to_s).first.chomp
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def stop(pid, started, command)
    run_bash(%(certification_stop_server #{pid} #{started.dump} #{command.dump}), "DEV_LIFECYCLE_SESSION_ID" => "session-1")
  end

  def test_a_reused_pid_with_another_start_time_is_not_signaled
    other = start_server(free_ports(1).first)
    sleep 0.2
    _output, error, status = stop(other, "Thu Jan  1 00:00:00 1970", identity(other, "command"))
    assert status.success?
    assert alive?(other), "a process with a different start time was signaled"
    assert_includes error, "no longer the server this run started"
    assert_empty calls
  end

  def test_a_reused_pid_with_another_command_is_not_signaled
    other = start_server(free_ports(1).first)
    sleep 0.2
    _output, error, status = stop(other, identity(other, "lstart"), "puma 7.2.4 (tcp://127.0.0.1:44327) [backend]")
    assert status.success?
    assert alive?(other), "a process with a different command line was signaled"
    assert_includes error, "no longer the server this run started"
    assert_empty calls
  end

  def test_the_original_server_is_stopped_and_released
    server = start_server(free_ports(1).first)
    sleep 0.2
    _output, error, status = stop(server, identity(server, "lstart"), identity(server, "command"))
    assert status.success?, error
    Timeout.timeout(5) { Process.wait(server) }
    @servers.delete(server)
    assert_equal "release process #{server} --session session-1\n", calls
  end

  def test_without_a_session_listening_is_not_awaited
    _output, _error, status = run_bash(%(certification_claim_listening_servers 999999 #{free_ports(1).first} "Never started"),
      "DEV_LIFECYCLE_SESSION_ID" => "")
    assert status.success?
    assert_empty calls
  end
end
