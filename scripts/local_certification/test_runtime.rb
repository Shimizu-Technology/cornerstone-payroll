# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"

class LocalCertificationRuntimeTest < Minitest::Test
  RUNTIME = File.expand_path("runtime.sh", __dir__)

  def setup
    @directory = Dir.mktmpdir("certification-runtime-test.")
    @calls = File.join(@directory, "calls")
    fake = File.join(@directory, "dev-lifecycle")
    File.write(fake, <<~SH)
      #!/bin/bash
      echo "$*" >> "#{@calls}"
      exit "${FAKE_CLAIM_STATUS:-0}"
    SH
    File.chmod(0o700, fake)
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  # Mirrors the drill's call: a refused claim fails the run.
  def claim(environment)
    script = %(source "#{RUNTIME}"; certification_claim_server 4242 "Synthetic server" || { echo refused >&2; exit 9; }; echo continued)
    Open3.capture3({ "PATH" => "#{@directory}:#{ENV.fetch('PATH')}" }.merge(environment), "bash", "-c", script)
  end

  def calls
    File.exist?(@calls) ? File.read(@calls) : ""
  end

  def test_without_a_session_nothing_is_claimed_and_the_run_continues
    output, _error, status = claim("DEV_LIFECYCLE_SESSION_ID" => "", "FAKE_CLAIM_STATUS" => "1")
    assert status.success?
    assert_equal "continued\n", output
    assert_empty calls
  end

  def test_with_a_session_the_server_is_claimed_in_that_session
    output, _error, status = claim("DEV_LIFECYCLE_SESSION_ID" => "session-1")
    assert status.success?
    assert_equal "continued\n", output
    assert_equal "claim process 4242 --session session-1 --reason Synthetic server\n", calls
  end

  def test_with_a_session_a_refused_claim_stops_the_run
    output, error, status = claim("DEV_LIFECYCLE_SESSION_ID" => "session-1", "FAKE_CLAIM_STATUS" => "1")
    assert_equal 9, status.exitstatus
    assert_includes error, "refused"
    refute_includes output, "continued"
  end
end
