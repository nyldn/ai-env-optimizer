# frozen_string_literal: true

require "cgi"
require "digest"
require "fileutils"

module AIOptimizer
  class Scheduler
    LABEL = "io.github.nyldn.ai-optimizer.daily"
    LOG_FILES = %w[daily.out.log daily.err.log].freeze
    WRAPPER_NAME = "ai-optimizer-maintenance-v1"
    # launchctl error 112 and 113: no such domain, no such service.
    NOT_LOADED_STATUSES = [112, 113].freeze
    # The exact layout of every launch agent this product has written since 0.1. Any other key,
    # such as Program, would make it a different job.
    OWNED_PLIST = %r{\A<\?xml[^>]*>\s*<!DOCTYPE[^>]*>\s*<plist\ version="1\.0">\s*<dict>\s*
      <key>Label</key>\s*<string>#{Regexp.escape(LABEL)}</string>\s*<key>ProgramArguments</key>\s*<array>\s*
      (?:<string>[^<]*/ai-optimizer-maintenance(?:-v1-[0-9a-f]{12})?</string>|
         (?:<string>/usr/bin/env</string>\s*)?<string>[^<]*/ai(?:-env)?-optimizer</string>\s*<string>run-maintenance</string>)
      \s*</array>
      (?:\s*<key>(?:ProcessType|StandardOutPath|StandardErrorPath)</key>\s*<string>[^<]*</string>|
         \s*<key>(?:StartCalendarInterval|EnvironmentVariables)</key>\s*
         <dict>(?:\s*<key>[^<]*</key>\s*(?:<string>[^<]*</string>|<integer>\d+</integer>))*\s*</dict>)*
      \s*</dict>\s*</plist>\s*\z}x.freeze
    LAUNCHER_NAME = /\Aai-optimizer-maintenance(?:-v1-[0-9a-f]{12})?\z/.freeze
    LAUNCHER_CONTENT = /\A#!\/bin\/sh\nexec (?:'.+'|"\$AI_OPTIMIZER_EXECUTABLE") run-maintenance\n\z/m.freeze

    attr_reader :launch_agents_dir, :data_dir, :executable, :uid, :runner

    def initialize(launch_agents_dir:, data_dir:, executable:, uid:, runner: CommandRunner.new)
      @launch_agents_dir = File.expand_path(launch_agents_dir)
      @data_dir = File.expand_path(data_dir)
      @executable = File.expand_path(executable)
      @uid = Integer(uid)
      @runner = runner
    end

    # True only for a maintenance launcher that this product wrote.
    def self.launcher?(path)
      File.basename(path).match?(LAUNCHER_NAME) && File.lstat(path).file? && File.binread(path).match?(LAUNCHER_CONTENT)
    end

    def plist_path
      File.join(launch_agents_dir, "#{LABEL}.plist")
    end

    def schedule(hour: 21, minute: 0, force_outside_window: false)
      hour = Integer(hour)
      minute = Integer(minute)
      validate_time(hour, minute, force_outside_window)
      ensure_owned_paths
      yield if block_given? # lets the caller claim the data directory once the request is valid
      FileUtils.mkdir_p(launch_agents_dir, mode: 0o700)
      secure_log_files
      write_maintenance_wrapper

      previous_content = File.file?(plist_path) ? File.binread(plist_path) : nil

      temporary = TemporaryFile.create(launch_agents_dir, LABEL, plist(hour, minute), 0o600)
      validation = runner.run(["/usr/bin/plutil", "-lint", temporary], timeout: 5)
      raise InternalError, "generated launchd plist failed validation" unless validation.success?

      was_loaded = loaded?
      if was_loaded
        bootout = runner.run(["/bin/launchctl", "bootout", service_target], timeout: 10)
        raise InternalError, "launchd bootout failed; previous schedule was preserved" unless bootout.success?
      end
      begin
        File.rename(temporary, plist_path)
        bootstrap
      rescue SystemCallError, InternalError
        restore_previous_schedule(previous_content, was_loaded)
        raise InternalError, previous_content ? "launchd bootstrap failed; previous schedule was restored" : "launchd bootstrap failed; nothing was scheduled"
      end

      { "label" => LABEL, "hour" => hour, "minute" => minute, "loaded" => true }
    ensure
      FileUtils.rm_f(temporary) if temporary
    end

    def status
      {
        "label" => LABEL,
        "plist_present" => File.file?(plist_path) && !File.symlink?(plist_path),
        "loaded" => loaded?
      }
    end

    def unschedule
      ensure_owned_paths
      if loaded?
        result = runner.run(["/bin/launchctl", "bootout", service_target], timeout: 10)
        raise InternalError, "launchd bootout failed; plist was preserved" unless result.success?
      end
      begin
        File.unlink(plist_path)
      rescue Errno::ENOENT
        nil
      rescue SystemCallError
        raise InternalError, "the evening job was stopped, but its launch agent file could not be removed, " \
          "so it would return at the next login; make the LaunchAgents folder writable and retry"
      end
      { "label" => LABEL, "loaded" => false, "plist_present" => false }
    end

    def self.inside_window?(time)
      time.hour >= 19 || time.hour < 2 || (time.hour == 2 && time.min.zero?)
    end

    private

    def validate_time(hour, minute, force)
      raise UsageError, "hour must be between 0 and 23" unless hour.between?(0, 23)
      raise UsageError, "minute must be between 0 and 59" unless minute.between?(0, 59)
      scheduled = Time.local(2026, 1, 1, hour, minute, 0)
      return if force || self.class.inside_window?(scheduled)

      raise UsageError, "schedule must be between 19:00 and 02:00 local time"
    end

    def ensure_owned_paths
      raise OwnershipError, "LaunchAgents directory must not be a symlink" if File.symlink?(launch_agents_dir)
      raise OwnershipError, "refusing to replace a symlinked launch agent" if File.symlink?(plist_path)
      return unless StorageWalk.present?(plist_path)

      content = File.file?(plist_path) ? File.binread(plist_path) : ""
      launcher = content[%r{<string>([^<]*/ai-optimizer-maintenance[^<]*)</string>}, 1]
      launcher = CGI.unescapeHTML(launcher) if launcher
      # A launcher that still exists must be one this product wrote. A deleted one proves nothing.
      foreign = launcher && StorageWalk.present?(launcher) && !self.class.launcher?(launcher)
      return if content.match?(OWNED_PLIST) && !foreign

      raise OwnershipError, "existing launch agent is not provably owned by AI Environment Optimizer"
    end

    def bootstrap
      result = runner.run(["/bin/launchctl", "bootstrap", domain_target, plist_path], timeout: 10)
      raise InternalError, "launchd bootstrap failed" unless result.success?
    end

    def restore_previous_schedule(previous_content, was_loaded)
      unless previous_content
        FileUtils.rm_f(plist_path)
        raise InternalError, "launchd bootstrap failed; the loaded job had no saved schedule to restore" if was_loaded

        return
      end

      if !File.file?(plist_path) || File.binread(plist_path) != previous_content
        TemporaryFile.replace(plist_path, previous_content, 0o600)
      end
      bootstrap if was_loaded
    rescue SystemCallError
      raise InternalError, "launchd bootstrap failed and the previous schedule could not be reloaded; run schedule again"
    rescue InternalError
      raise unless previous_content

      raise InternalError, "launchd bootstrap failed and the previous schedule could not be reloaded; run schedule again"
    end

    def secure_log_files
      raise OwnershipError, "data directory must not be a symlink" if File.symlink?(data_dir)

      log_dir = File.join(data_dir, "logs")
      raise OwnershipError, "log directory must not be a symlink" if File.symlink?(log_dir)

      FileUtils.mkdir_p(log_dir, mode: 0o700)
      File.chmod(0o700, log_dir)
      LOG_FILES.each do |name|
        path = File.join(log_dir, name)
        raise OwnershipError, "refusing to use a symlinked log file" if File.symlink?(path)

        # Without NONBLOCK, opening a named pipe would wait forever.
        flags = File::WRONLY | File::CREAT | File::APPEND | File::NOFOLLOW | File::NONBLOCK
        File.open(path, flags, 0o600) do |file|
          raise OwnershipError, "refusing to use a log that is not a regular file" unless file.stat.file?
          raise OwnershipError, "refusing to use a hard-linked log file" if file.stat.nlink > 1

          file.chmod(0o600)
        end
        TemporaryFile.remove_access_lists(path)
      end
    rescue Errno::ELOOP
      raise OwnershipError, "refusing to use a symlinked log file"
    rescue Errno::ENXIO
      raise OwnershipError, "refusing to use a log that is not a regular file"
    end

    def maintenance_wrapper_path
      digest = Digest::SHA256.hexdigest(executable)[0, 12]
      File.join(data_dir, "bin", "#{WRAPPER_NAME}-#{digest}")
    end

    def maintenance_wrapper_content
      "#!/bin/sh\nexec #{shell_quote(executable)} run-maintenance\n"
    end

    def shell_quote(value)
      "'#{value.gsub("'", %q('"'"'))}'"
    end

    def write_maintenance_wrapper
      bin_dir = File.dirname(maintenance_wrapper_path)
      raise OwnershipError, "maintenance bin directory must not be a symlink" if File.symlink?(bin_dir)
      raise OwnershipError, "refusing to replace a symlinked maintenance launcher" if File.symlink?(maintenance_wrapper_path)

      FileUtils.mkdir_p(bin_dir, mode: 0o700)
      File.chmod(0o700, bin_dir)
      if File.exist?(maintenance_wrapper_path)
        existing = File.file?(maintenance_wrapper_path) && File.binread(maintenance_wrapper_path)
        expected = maintenance_wrapper_content.dup.force_encoding(Encoding::BINARY)
        raise OwnershipError, "existing maintenance launcher does not match AI Environment Optimizer" unless existing == expected
        raise OwnershipError, "refusing to use a hard-linked maintenance launcher" if File.stat(maintenance_wrapper_path).nlink > 1

        File.chmod(0o700, maintenance_wrapper_path)
        return
      end

      TemporaryFile.replace(maintenance_wrapper_path, maintenance_wrapper_content, 0o700)
    end

    def loaded?
      result = runner.run(["/bin/launchctl", "print", service_target], timeout: 5)
      return false if NOT_LOADED_STATUSES.include?(result.status)
      raise InternalError, "launchd state could not be determined" unless result.success?

      # Only this folder's launch agent may be stopped. A job loaded from anywhere else is
      # reported, because calling it absent would leave it running after an uninstall.
      registered = result.stdout.to_s[/^\s*path = (.+)$/, 1].to_s
      # Two different paths can look the same once private parts are redacted.
      return true if registered == Redactor.scrub(plist_path, home: Dir.home) && !registered.include?("redacted]")
      return true if registered.start_with?("/", "~/") && File.identical?(File.expand_path(registered), plist_path)

      if registered.include?("redacted]")
        raise OwnershipError, "the loaded evening job's folder has a name that looks like a secret, so it could not be " \
          "compared; stop the job with launchctl bootout #{service_target} and retry"
      end
      raise OwnershipError, "an evening job is loaded that was not scheduled from this LaunchAgents folder; " \
        "set AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR to the folder it was scheduled from and retry"
    end

    def domain_target
      "gui/#{uid}"
    end

    def service_target
      "#{domain_target}/#{LABEL}"
    end

    def plist(hour, minute)
      log_dir = File.join(data_dir, "logs")
      <<~PLIST
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key>
          <string>#{LABEL}</string>
          <key>ProgramArguments</key>
          <array>
            <string>#{escape(maintenance_wrapper_path)}</string>
          </array>
          <key>StartCalendarInterval</key>
          <dict>
            <key>Hour</key>
            <integer>#{hour}</integer>
            <key>Minute</key>
            <integer>#{minute}</integer>
          </dict>
          <key>ProcessType</key>
          <string>Background</string>
          <key>EnvironmentVariables</key>
          <dict>
            <key>PATH</key>
            <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
            <key>AI_ENV_OPTIMIZER_DATA_DIR</key>
            <string>#{escape(data_dir)}</string>
          </dict>
          <key>StandardOutPath</key>
          <string>#{escape(File.join(log_dir, "daily.out.log"))}</string>
          <key>StandardErrorPath</key>
          <string>#{escape(File.join(log_dir, "daily.err.log"))}</string>
        </dict>
        </plist>
      PLIST
    end

    def escape(value)
      CGI.escapeHTML(value.to_s)
    end
  end
end
