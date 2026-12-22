# frozen_string_literal: true

require "json"
require "optparse"
require "rbconfig"

module AIOptimizer
  class CLI
    HELP = <<~HELP
      AI Environment Optimizer keeps a macOS Claude Code and Codex environment understandable.

      Usage:
        ai-env-optimizer setup [--workspace-root PATH] [--schedule] [--[no-]unattended] [--[no-]weekly-disk-preview]
        ai-env-optimizer doctor [--json] [--strict]
        ai-env-optimizer scan [--json] [--strict] [--workspace-root PATH]
        ai-env-optimizer agent-context [--json] [--strict] [--workspace-root PATH]
        ai-env-optimizer storage [--json] [--strict]
        ai-env-optimizer storage cleanup [--dry-run] [--older-than DAYS] [--min-size MB] [--json]
        ai-env-optimizer storage cleanup --apply TOKEN [--older-than DAYS] [--min-size MB] [--json]
        ai-env-optimizer disk [--json]
        ai-env-optimizer disk --apply TOKEN [--json]
        ai-env-optimizer report [--json]
        ai-env-optimizer schedule [--hour H] [--minute M] [--force-outside-window]
        ai-env-optimizer schedule status
        ai-env-optimizer unschedule
        ai-env-optimizer version
        ai-env-optimizer help

      doctor, scan, agent-context, storage, and cleanup --dry-run are read-only.
      disk runs Mole's preview and saves the list; only disk --apply moves anything, to the Trash.
      Exit codes: 0 no required check failed, 1 findings need attention, 2 usage error, 3 could not complete.
      Scheduling is opt-in and owns only:
        #{Scheduler::LABEL}
    HELP

    def self.start(argv, stdout: $stdout, stderr: $stderr, env: ENV)
      new(stdout: stdout, stderr: stderr, env: env).run(argv)
    rescue UsageError, OptionParser::ParseError => error
      # Parser messages repeat what was typed, which can be a private path.
      stderr.puts("Usage error: #{error.is_a?(UsageError) ? error.message : error.reason}")
      stderr.puts(HELP)
      2
    rescue Interrupt
      130 # Ruby would print a backtrace, which contains private paths
    rescue StandardError => error
      # Only this product's own messages are known to be free of paths and names.
      message = case error
                when Error then error.message
                when SystemCallError then error.class.new.message
                else "unexpected #{error.class}"
                end
      stderr.puts(
        "AI Environment Optimizer could not complete: " \
        "#{Redactor.scrub(message, home: env["HOME"] || Dir.home)}"
      )
      3
    end

    def initialize(stdout:, stderr:, env:)
      @stdout = stdout
      @stderr = stderr
      @env = env
    end

    def run(argv)
      args = argv.dup
      command = args.shift || "help"
      case command
      when "help", "-h", "--help"
        @stdout.write(HELP)
        0
      when "version", "--version"
        @stdout.puts("ai-env-optimizer #{VERSION}")
        0
      when "doctor"
        run_diagnostic(args, Doctor)
      when "scan"
        run_diagnostic(args, Scanner)
      when "agent-context"
        run_agent_context(args)
      when "storage"
        run_storage(args)
      when "disk"
        run_disk(args)
      when "setup"
        run_setup(args)
      when "schedule"
        run_schedule(args)
      when "unschedule"
        require_no_args(args)
        run_unschedule
      when "report"
        run_report(args)
      when "run-maintenance"
        require_no_args(args)
        run_maintenance
      else
        raise UsageError, "unknown command"
      end
    end

    private

    def run_diagnostic(args, engine_class)
      options = { json: false, strict: false, workspace_root: nil }
      parser = OptionParser.new do |opts|
        opts.on("--json") { options[:json] = true }
        opts.on("--strict") { options[:strict] = true }
        if engine_class == Scanner
          opts.on("--workspace-root PATH") { |path| options[:workspace_root] = path }
        end
      end
      parser.parse!(args)
      require_no_args(args)

      report = engine_class.new(build_context(options[:workspace_root])).run
      @stdout.write(options[:json] ? report.to_json + "\n" : report.to_text)
      report.exit_code(strict: options[:strict])
    end

    def run_setup(args)
      options = { workspace_root: nil, schedule: false }
      parser = OptionParser.new do |opts|
        opts.on("--workspace-root PATH") { |path| options[:workspace_root] = path }
        opts.on("--schedule") { options[:schedule] = true }
        opts.on("--[no-]unattended") { |value| options["unattended"] = value }
        opts.on("--[no-]weekly-disk-preview") { |value| options["weekly_disk_preview"] = value }
      end
      parser.parse!(args)
      require_no_args(args)

      saved = begin
        config.load
      rescue ConfigError
        config.defaults
      end
      workspace_root = expand_workspace(options[:workspace_root] || saved["workspace_root"])
      # A saved folder can be on a volume that is not mounted now, and is not what is being changed.
      kept = !options[:workspace_root] && StorageWalk.present?(config.path) && options.keys.any? { |key| key.is_a?(String) }
      unless kept || Dir.exist?(workspace_root)
        raise UsageError, "workspace root must be an existing directory; choose one with --workspace-root"
      end

      values = saved.merge("workspace_root" => workspace_root)
                    .merge(options.select { |key, _value| key.is_a?(String) })
      @stdout.puts("AI Environment Optimizer will create:")
      # Only the standard location is shown; chosen paths can contain private names.
      standard = config.data_dir == Config.default_data_dir(home_dir)
      @stdout.puts("  #{standard ? display_path(config.path) : "config.json in the data folder you chose"}")
      @stdout.puts("Workspace root: #{workspace_root == File.join(home_dir, "git") ? "~/git" : "saved as given"}")
      config.save(values)
      if options[:schedule]
        scheduler.schedule(hour: 21, minute: 0)
        values["schedule"] = { "enabled" => true, "hour" => 21, "minute" => 0 }
        config.save(values)
        @stdout.puts("Evening doctor scheduled for 21:00 local time.")
      end
      if options["weekly_disk_preview"] && build_context(nil, path: maintenance_path).executable_paths("mole").empty?
        @stdout.puts("The weekly disk preview needs Mole, which was not found. Run: brew install mole")
      end
      @stdout.puts("Ready. Run: ai-env-optimizer doctor")
      0
    end

    def run_storage(args)
      if args.first == "cleanup"
        args.shift
        return run_storage_cleanup(args)
      end

      options = { json: false, strict: false }
      parser = OptionParser.new do |opts|
        opts.on("--json") { options[:json] = true }
        opts.on("--strict") { options[:strict] = true }
      end
      parser.parse!(args)
      require_no_args(args)

      report = build_storage_report
      @stdout.write(options[:json] ? report.to_json + "\n" : report.to_text)
      report.exit_code(strict: options[:strict])
    end

    def run_storage_cleanup(args)
      options = {
        json: false,
        dry_run: false,
        apply_token: nil,
        older_than_days: CleanupPlanner::DEFAULT_OLDER_THAN_DAYS,
        min_size_mb: CleanupPlanner::DEFAULT_MIN_SIZE_MB
      }
      parser = OptionParser.new do |opts|
        opts.on("--dry-run") { options[:dry_run] = true }
        opts.on("--apply TOKEN") { |value| options[:apply_token] = value }
        opts.on("--older-than DAYS", Integer) { |value| options[:older_than_days] = value }
        opts.on("--min-size MB", Integer) { |value| options[:min_size_mb] = value }
        opts.on("--json") { options[:json] = true }
      end
      parser.parse!(args)
      require_no_args(args)
      if options[:dry_run] && options[:apply_token]
        raise UsageError, "choose either --dry-run or --apply"
      end
      if options[:apply_token] && !options[:apply_token].match?(/\A[0-9a-f]{64}\z/)
        raise UsageError, "cleanup token must be 64 lowercase hexadecimal characters"
      end

      catalog = build_storage_catalog
      planner = CleanupPlanner.new(
        sources: catalog.sources,
        home: home_dir,
        data_dir: data_dir
      )
      if options[:apply_token]
        result = CleanupExecutor.new(
          planner: planner,
          config: config,
          trash_root: File.join(home_dir, ".Trash")
        ).apply(
          token: options[:apply_token],
          older_than_days: options[:older_than_days],
          min_size_mb: options[:min_size_mb]
        )
        public_result = result.reject { |key, _value| key == "trash_path_for_test" }
        if options[:json]
          @stdout.puts(JSON.generate(public_result))
        else
          @stdout.puts(
            "Cleanup #{public_result.fetch("status")}: " \
            "#{public_result.fetch("moved_files")} files moved to " \
            "Trash/#{public_result.fetch("trash_folder")}"
          )
        end
        return 0
      end

      plan = planner.preview(
        older_than_days: options[:older_than_days],
        min_size_mb: options[:min_size_mb]
      )
      if options[:json]
        @stdout.puts(JSON.generate(plan.to_h))
      else
        summary = plan.to_h.fetch("summary")
        @stdout.puts("Cleanup preview: #{summary.fetch("candidate_files")} files, #{summary.fetch("allocated_bytes")} allocated bytes")
        plan.to_h.fetch("sources").each do |source|
          @stdout.puts("  #{source.fetch("id")}: #{source.fetch("candidate_files")} files, #{source.fetch("allocated_bytes")} allocated bytes")
        end
        if plan.candidates.empty?
          @stdout.puts("Nothing is eligible for cleanup.")
          return 0
        end
        @stdout.puts("Token: #{plan.token}")
        @stdout.puts(
          "Apply: ai-env-optimizer storage cleanup --apply #{plan.token} " \
          "--older-than #{plan.older_than_days} --min-size #{plan.min_size_mb}"
        )
      end
      0
    end

    def run_disk(args)
      options = { json: false, apply_token: nil }
      OptionParser.new do |opts|
        opts.on("--json") { options[:json] = true }
        opts.on("--apply TOKEN") { |value| options[:apply_token] = value }
      end.parse!(args)
      require_no_args(args)
      token = options[:apply_token]
      raise UsageError, "disk token must be 64 lowercase hexadecimal characters" if token && !token.match?(/\A[0-9a-f]{64}\z/)

      cleanup = build_disk_cleanup(@env["PATH"].to_s)
      result = token ? cleanup.apply(token) : cleanup.preview
      if options[:json]
        @stdout.puts(JSON.generate(token ? result : result.merge("list" => disk_list)))
        return 0
      end
      if token
        @stdout.puts("Moved #{items(result.fetch("moved_items"))}, about #{gigabytes(result.fetch("moved_bytes"))} when previewed, to Trash/#{result.fetch("trash_folder")}.")
        print_unknown_sizes(result)
        @stdout.puts("Left in place: #{result.fetch("skipped_items")}. The space is free once you empty the Trash.")
        return 0
      end
      @stdout.puts("Disk preview: about #{gigabytes(result.fetch("reclaimable_bytes"))} in #{items(result.fetch("items"))}. Nothing was moved.")
      print_unknown_sizes(result)
      if result.fetch("left_out").positive?
        @stdout.puts("  Left out: #{items(result.fetch("left_out"))} protected, repeated, outside your home folder, or not readable")
      end
      result.fetch("sections").each do |section|
        @stdout.puts("  #{section.fetch("name")}: #{items(section.fetch("items"))}, about #{gigabytes(section.fetch("bytes"))}")
      end
      return 0 if result.fetch("items").zero?

      @stdout.puts("Read the exact list first: #{disk_list}")
      @stdout.puts("Move exactly these items to the Trash within an hour: ai-env-optimizer disk --apply #{result.fetch("token")}")
      0
    end

    def items(count)
      "#{count} #{count == 1 ? "item" : "items"}"
    end

    def gigabytes(bytes)
      format("%.1f GB", bytes / 1_000_000_000.0)
    end

    def print_unknown_sizes(result)
      count = result.fetch("unknown_sizes")
      @stdout.puts("  Size unknown for #{items(count)}, not included in the total") if count.positive?
    end

    # Only the standard place is shown; a custom one can contain a private name.
    def disk_list
      return "#{DiskCleanup::APPROVAL_LIST} in your data folder" unless data_dir == Config.default_data_dir(home_dir)

      Redactor.scrub(File.join(data_dir, DiskCleanup::APPROVAL_LIST), home: home_dir)
    end

    def build_disk_cleanup(path)
      context = build_context(nil, path: path)
      DiskCleanup.new(home: home_dir, data_dir: data_dir, runner: context.runner, executable: context.executable_paths("mole").first)
    end

    def run_agent_context(args)
      options = { json: false, strict: false, workspace_root: nil }
      parser = OptionParser.new do |opts|
        opts.on("--json") { options[:json] = true }
        opts.on("--strict") { options[:strict] = true }
        opts.on("--workspace-root PATH") { |path| options[:workspace_root] = path }
      end
      parser.parse!(args)
      require_no_args(args)

      context = build_context(options[:workspace_root])
      agent_context = AgentContext.new(
        doctor_report: Doctor.new(context).run,
        scan_report: Scanner.new(context).run
      )
      @stdout.write(options[:json] ? agent_context.to_json + "\n" : agent_context.to_text)
      agent_context.exit_code(strict: options[:strict])
    end

    def run_schedule(args)
      if args.first == "status"
        args.shift
        require_no_args(args)
        state = scheduler.status
        @stdout.puts(state["loaded"] ? "scheduled and loaded" : "not loaded")
        @stdout.puts("plist: #{state["plist_present"] ? "present" : "absent"}")
        return 0
      end

      options = { hour: 21, minute: 0, force: false }
      parser = OptionParser.new do |opts|
        opts.on("--hour H", Integer) { |value| options[:hour] = value }
        opts.on("--minute M", Integer) { |value| options[:minute] = value }
        opts.on("--force-outside-window") { options[:force] = true }
      end
      parser.parse!(args)
      require_no_args(args)
      values = nil
      state = scheduler.schedule(
        hour: options[:hour],
        minute: options[:minute],
        force_outside_window: options[:force]
      ) do
        # Damaged configuration stops the request before launchd changes.
        config.claim
        values = config.load
      end
      values["schedule"] = { "enabled" => true, "hour" => options[:hour], "minute" => options[:minute] }
      begin
        config.save(values)
      rescue Error, SystemCallError
        raise InternalError, "the evening job is active, but its configuration could not be saved; run schedule again"
      end
      @stdout.puts("Scheduled #{state.fetch("label")} at #{format("%02d:%02d", options[:hour], options[:minute])} local time.")
      0
    end

    def run_unschedule
      scheduler.unschedule
      begin
        if StorageWalk.present?(config.path)
          values = config.load
          values["schedule"] = values.fetch("schedule").merge("enabled" => false)
          config.save(values)
        end
      rescue ConfigError, OwnershipError, SystemCallError
        # The job is already gone; damaged state must not make that look like a failure.
        @stderr.puts("Saved configuration could not be updated; run ai-env-optimizer doctor.")
      end
      @stdout.puts("Schedule removed.")
      0
    end

    def run_report(args)
      options = { json: false }
      OptionParser.new { |opts| opts.on("--json") { options[:json] = true } }.parse!(args)
      require_no_args(args)
      payload = Maintenance.latest_receipt(data_dir)
      if payload.nil?
        @stdout.puts(options[:json] ? JSON.generate("status" => "no_report") : "No scheduled-run report yet.")
        return 0
      end
      begin
        completed = Maintenance.last_completed(data_dir) if %w[skipped_outside_window unknown].include?(payload.fetch("status"))
      rescue SystemCallError
        unreadable = true
      end
      if options[:json]
        payload = payload.merge("last_completed" => completed) if completed
        payload = payload.merge("last_completed_unreadable" => true) if unreadable
        @stdout.puts(JSON.generate(payload))
      else
        @stdout.puts("Latest maintenance: #{payload.fetch("status")}")
        @stdout.puts("Generated: #{payload.fetch("generated_at")}")
        @stdout.puts("Reason: #{payload.fetch("reason")}") if payload.key?("reason")
        @stdout.puts("Last completed run: #{completed.fetch("generated_at")}, #{completed.fetch("status")}") if completed
        @stdout.puts("Last completed run: the stored receipts could not be read") if unreadable
        if (storage = (completed || payload)["storage"])
          measured = storage.key?("unknown_sources") ? "#{storage["unknown_sources"]} unknown locations" : "it could not be measured"
          @stdout.puts("Storage: #{storage.fetch("status")}, #{measured}")
        end
        if (disk = (completed || payload)["disk"])
          size = disk.key?("reclaimable_bytes") ? "about #{gigabytes(disk["reclaimable_bytes"])} can go; review it with ai-env-optimizer disk" : "could not complete"
          @stdout.puts("Disk preview on #{disk.fetch("checked_at")[0, 10]}: #{size}")
          print_unknown_sizes({ "unknown_sizes" => 0 }.merge(disk))
        end
        print_problems(completed || payload)
      end
      payload.fetch("exit_code")
    end

    def print_problems(payload)
      problems = payload["problems"]
      return unless problems

      open = problems.map { |id, status| "#{id} (#{status})" }
      @stdout.puts("Open problems: #{open.empty? ? "none" : open.join(", ")}")
      changes = payload["changes"]
      return @stdout.puts("Changes: no earlier completed run to compare with.") unless changes

      { "New" => "new", "Worse" => "worsened", "Resolved" => "resolved" }.each do |label, key|
        ids = changes.fetch(key)
        @stdout.puts("#{label}: #{ids.empty? ? "none" : ids.join(", ")}")
      end
    end

    # launchd supplies a minimal PATH that hides normally installed tools.
    def maintenance_path
      [@env.fetch("PATH", ""), File.join(home_dir, ".local", "bin"), "/opt/homebrew/bin", "/usr/local/bin"]
        .reject(&:empty?).join(File::PATH_SEPARATOR)
    end

    def send_notification(message)
      CommandRunner.new(home: home_dir).run(
        ["/usr/bin/osascript", "-e", "on run argv",
         "-e", "display notification (item 1 of argv) with title \"AI Environment Optimizer\"",
         "-e", "end run", message], timeout: 10
      )
    end

    def run_maintenance
      config.claim
      values = begin
        config.load if StorageWalk.present?(config.path)
      rescue ConfigError, OwnershipError
        nil
      end
      # Without a saved or usual workspace root, launchd's own folder would be scanned instead.
      engine = (values || Dir.exist?(File.join(home_dir, "git"))) ? Scanner : Doctor
      maintenance = Maintenance.new(
        data_dir: data_dir,
        doctor: -> { engine.new(build_context(nil, path: maintenance_path)).run },
        disk: (-> { build_disk_cleanup(maintenance_path).preview } if values && values["weekly_disk_preview"] == true),
        storage: -> { build_storage_report },
        warning_bytes: config.storage_warning_bytes,
        notifier: method(:send_notification)
      )
      receipt = maintenance.run
      @stdout.puts(JSON.generate(receipt))
      receipt.fetch("exit_code")
    rescue StandardError
      # No receipt could be written, so this is the only visible sign.
      send_notification("The evening check could not complete. Run ai-env-optimizer doctor.")
      raise
    end

    def build_context(workspace_override, path: @env["PATH"].to_s)
      runner = CommandRunner.new(home: home_dir, path: path)
      values = begin
        config.load
      rescue ConfigError, OwnershipError
        config.defaults
      end
      workspace_root = expand_workspace(workspace_override || values.fetch("workspace_root"))
      architecture_result = runner.run(["/usr/bin/uname", "-m"], timeout: 3)
      version_result = runner.run(["/usr/bin/sw_vers", "-productVersion"], timeout: 3)
      CheckContext.new(
        home: home_dir,
        data_dir: data_dir,
        workspace_root: workspace_root,
        path: path,
        runner: runner,
        platform: RbConfig::CONFIG.fetch("host_os", ""),
        architecture: architecture_result.success? ? architecture_result.stdout.strip : "unknown",
        macos_version: version_result.success? ? version_result.stdout.strip : "",
        application_roots: ["/Applications", File.join(home_dir, "Applications")],
        environment_names: @env.to_h.reject { |_name, value| value.to_s.empty? }.keys,
        unattended: values["unattended"] == true
      )
    end

    def expand_workspace(path)
      File.expand_path(path)
    rescue ArgumentError
      raise UsageError, "workspace root is not a usable path"
    end

    def build_storage_report
      catalog = build_storage_catalog
      measurements = StorageScanner.new(
        sources: catalog.sources,
        home: home_dir,
        data_dir: data_dir
      ).scan
      StorageReport.new(measurements, warning_bytes: config.storage_warning_bytes)
    end

    def build_storage_catalog
      StorageCatalog.new(home: home_dir, data_dir: data_dir)
    end

    def home_dir
      @home_dir ||= File.expand_path(@env["HOME"] || Dir.home)
    end

    def config
      @config ||= Config.new(data_dir: data_dir)
    end

    def data_dir
      @data_dir ||= File.expand_path(
        env_value("AI_ENV_OPTIMIZER_DATA_DIR", "AI_OPTIMIZER_DATA_DIR") || Config.default_data_dir
      )
    end

    def scheduler
      @scheduler ||= Scheduler.new(
        launch_agents_dir: File.expand_path(
          env_value("AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR", "AI_OPTIMIZER_LAUNCH_AGENTS_DIR") ||
            File.join(Dir.home, "Library", "LaunchAgents")
        ),
        data_dir: data_dir,
        executable: executable_path,
        uid: Process.uid
      )
    end

    def executable_path
      program = $PROGRAM_NAME
      return File.expand_path(program) if program.include?(File::SEPARATOR)

      @env.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |directory|
        candidate = File.join(directory, program)
        return File.expand_path(candidate) if File.file?(candidate) && File.executable?(candidate)
      end
      File.expand_path(program)
    end

    def require_no_args(args)
      raise UsageError, "unexpected arguments: #{args.length}" unless args.empty?
    end

    def env_value(canonical, legacy)
      @env[canonical] || @env[legacy]
    end

    def display_path(path)
      Redactor.scrub(path, home: Dir.home)
    end
  end
end
