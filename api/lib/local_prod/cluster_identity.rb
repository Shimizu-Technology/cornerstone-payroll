# frozen_string_literal: true

require "open3"

module LocalProd
  # The Ruby twin of ops/local-prod/lib.sh's two-stage cluster identity check,
  # for code that writes to the mirror's database by itself
  # (DemoGuards.install!), so a direct rake call, without up.sh or maint.sh in
  # front of it, can't reach any other database. Read-only: files under the
  # mirror's home and SELECTs on the connection it was given.
  #
  # The home is the parent of LOCAL_MAIL_CAPTURE_DIR (up.sh writes it as
  # $STATE/mail, and LOCAL_STORAGE_ROOT as $STATE/storage).
  # - Stage 1: the home is a real, marked directory; its pg/data is canonical;
  #   postmaster.pid names that directory, port 55432 and a running postgres
  #   -D on it; postgresql.conf says port 55432 (postgresql.auto.conf doesn't
  #   override it); and the server reports that data directory, port and
  #   socket directory.
  # - Stage 2: the connection is to cornerstone_payroll on 127.0.0.1:55432,
  #   as the expected role, in a database owned by cornerstone_owner.
  module ClusterIdentity
    class Refused < StandardError; end

    DATABASE = "cornerstone_payroll"
    HOST = "127.0.0.1"
    PORT = 55_432
    OWNER = "cornerstone_owner"
    MARKER = ".cornerstone-local-prod"

    module_function

    def verify!(connection:, env: ENV, role: OWNER)
      home = home!(env)
      data = File.join(home, "pg", "data")
      stage1!(connection, home, data)
      stage2!(connection, role, data)
      true
    end

    def home!(env)
      mail = env["LOCAL_MAIL_CAPTURE_DIR"].to_s
      refuse!("LOCAL_MAIL_CAPTURE_DIR is not an absolute path under a mirror home") unless mail.start_with?("/") && File.basename(mail) == "mail"
      home = File.dirname(mail)
      refuse!("LOCAL_STORAGE_ROOT is not #{home}/storage") unless env["LOCAL_STORAGE_ROOT"].to_s == File.join(home, "storage")
      refuse!("#{home} is not a canonical directory") unless File.directory?(home) && !File.symlink?(home) && File.realpath(home) == home
      marker = File.join(home, MARKER)
      refuse!("#{home} has no #{MARKER} marker") unless File.file?(marker) && !File.symlink?(marker)
      home
    end

    def stage1!(connection, home, data)
      unless File.directory?(data) && !File.symlink?(data) && !File.symlink?(File.dirname(data)) && File.realpath(data) == data
        refuse!("#{data} is not the canonical data directory")
      end
      pidfile = File.join(data, "postmaster.pid")
      refuse!("#{pidfile} is missing") unless File.file?(pidfile) && !File.symlink?(pidfile)
      lines = File.readlines(pidfile, chomp: true)
      pid = lines[0].to_s.strip
      refuse!("postmaster.pid names another data directory") unless lines[1] == data
      refuse!("postmaster.pid says port #{lines[3].to_s.strip}, not #{PORT}") unless lines[3].to_s.strip == PORT.to_s
      refuse!("postmaster.pid names no running process") unless pid.match?(/\A[1-9]\d*\z/) && alive?(Integer(pid))
      refuse!("pid #{pid} is not postgres -D #{data}") unless command_of(pid).then { |command| command.include?("postgres") && command.include?("-D #{data}") }
      refuse!("#{data}/postgresql.conf does not set port = #{PORT}") unless conf_port(File.join(data, "postgresql.conf")) == PORT.to_s
      auto = conf_port(File.join(data, "postgresql.auto.conf"))
      refuse!("postgresql.auto.conf overrides the port") unless auto.nil? || auto == PORT.to_s
      settings = connection.select_rows(<<~SQL).first
        SELECT current_setting('data_directory'), current_setting('port'), current_setting('unix_socket_directories')
      SQL
      refuse!("the server is another cluster") unless settings == [ data, PORT.to_s, File.join(home, "pg", "run") ]
    end

    def stage2!(connection, role, data)
      row = connection.select_rows(<<~SQL).first
        SELECT current_database(), host(inet_server_addr()), inet_server_port()::text, current_user,
               (SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()), current_setting('data_directory')
      SQL
      want = [ DATABASE, HOST, PORT.to_s, role, OWNER, data ]
      refuse!("#{HOST}:#{PORT} is not this mirror's #{DATABASE} owned by #{OWNER}, as #{role}") unless row == want
    end

    # For a role that can't read data_directory (payroll_app): the stage 2
    # facts its own connection can see.
    def verify_connection!(connection:)
      row = connection.select_rows(<<~SQL).first
        SELECT current_database(), host(inet_server_addr()), inet_server_port()::text,
               (SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database())
      SQL
      refuse!("the connection is not this mirror's #{DATABASE} on #{HOST}:#{PORT}") unless row == [ DATABASE, HOST, PORT.to_s, OWNER ]
      true
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH, Errno::EPERM
      false
    end

    def command_of(pid)
      output, status = Open3.capture2("ps", "-ww", "-p", pid.to_s, "-o", "command=")
      status.success? ? output.strip : ""
    end

    def conf_port(path)
      return unless File.file?(path)

      File.readlines(path).filter_map { |line| line[/\A\s*port\s*=\s*(\d+)/, 1] }.last
    end

    def refuse!(message) = raise(Refused, "cluster identity: #{message}")
  end
end
