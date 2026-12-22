# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

class CLITest < Minitest::Test
  BIN = File.expand_path("../bin/ai-env-optimizer", __dir__)

  def run_cli(*args, env: {})
    Open3.capture3(env, "/usr/bin/ruby", BIN, *args)
  end

  def test_version_and_help
    stdout, stderr, status = run_cli("version")
    assert status.success?, stderr
    assert_equal "ai-env-optimizer #{AIOptimizer::VERSION}\n", stdout

    stdout, stderr, status = run_cli("help")
    assert status.success?, stderr
    assert_includes stdout, "doctor"
    assert_includes stdout, "schedule"
    assert_includes stdout, "doctor, scan, agent-context, storage, and cleanup --dry-run are read-only"
  end

  def test_generic_error_redacts_the_current_home
    in_tmpdir do |home|
      failing = Object.new
      failing.define_singleton_method(:run) do |_argv|
        raise Errno::ENOENT, File.join(home, "private", "missing")
      end
      stdout = StringIO.new
      stderr = StringIO.new

      status = AIOptimizer::CLI.stub(:new, failing) do
        AIOptimizer::CLI.start([], stdout: stdout, stderr: stderr, env: { "HOME" => home })
      end

      assert_equal 3, status
      refute_includes stderr.string, home
      refute_includes stderr.string, "missing"
      assert_includes stderr.string, "No such file or directory"
    end
  end

  def test_doctor_json_is_one_document
    in_tmpdir do |dir|
      stdout, stderr, status = run_cli("doctor", "--json", env: { "AI_OPTIMIZER_DATA_DIR" => File.join(dir, "data") })
      assert_includes [0, 1], status.exitstatus, stderr
      payload = JSON.parse(stdout)
      assert payload.key?("findings")
      assert_empty stderr
    end
  end

  def test_agent_context_json_is_one_actionable_document
    in_tmpdir do |dir|
      stdout, stderr, status = run_cli(
        "agent-context", "--json", "--workspace-root", dir,
        env: { "AI_OPTIMIZER_DATA_DIR" => File.join(dir, "data") }
      )
      assert_includes [0, 1], status.exitstatus, stderr
      payload = JSON.parse(stdout)
      assert_equal "ai-env-optimizer", payload.fetch("product")
      assert_includes payload.fetch("compatibility").fetch("legacy_names"), "ai-optimizer"
      assert_equal "read_only_advisor", payload.fetch("mode")
      assert payload.fetch("agent_contract").fetch("workflow").any?
      assert payload.fetch("reports").fetch("doctor").fetch("findings").is_a?(Array)
      assert payload.fetch("reports").fetch("scan").fetch("findings").is_a?(Array)
      assert_empty stderr
    end
  end

  def test_storage_json_is_read_only_path_free_and_canonical
    in_tmpdir do |dir|
      private_name = File.join(dir, ".codex", "sessions", "private-project")
      FileUtils.mkdir_p(private_name)
      File.write(File.join(private_name, "secret-session.jsonl"), "private")
      data_dir = File.join(dir, "product-data")

      stdout, stderr, status = run_cli(
        "storage", "--json",
        env: { "HOME" => dir, "AI_ENV_OPTIMIZER_DATA_DIR" => data_dir }
      )
      assert status.success?, stderr
      payload = JSON.parse(stdout)
      assert_equal "ai-env-optimizer", payload.fetch("product")
      assert payload.fetch("sources").all? { |item| !item.key?("path") }
      refute_includes stdout, "private-project"
      refute_includes stdout, "secret-session.jsonl"
      refute File.exist?(data_dir)
      assert_empty stderr
    end
  end

  def test_storage_cleanup_preview_is_read_only_and_path_free
    in_tmpdir do |dir|
      cache = File.join(dir, "Library", "Application Support", "Claude", "Cache")
      FileUtils.mkdir_p(cache)
      candidate = File.join(cache, "private-cache-entry")
      File.open(candidate, "wb") { |file| file.write("x" * 1024 * 1024) }
      old = Time.now - (45 * 86_400)
      File.utime(old, old, candidate)
      data_dir = File.join(dir, "product-data")
      before = File.stat(candidate)

      stdout, stderr, status = run_cli(
        "storage", "cleanup", "--dry-run", "--older-than", "30",
        "--min-size", "1", "--json",
        env: { "HOME" => dir, "AI_ENV_OPTIMIZER_DATA_DIR" => data_dir }
      )

      assert status.success?, stderr
      payload = JSON.parse(stdout)
      assert_equal "dry_run", payload.fetch("mode")
      assert_match(/\A[0-9a-f]{64}\z/, payload.fetch("token"))
      assert_equal 1, payload.fetch("summary").fetch("candidate_files")
      refute_includes stdout, "private-cache-entry"
      refute_includes stdout, dir
      refute File.exist?(data_dir)
      assert_equal before.mtime, File.stat(candidate).mtime
      assert_equal before.size, File.stat(candidate).size
      assert_empty stderr
    end
  end

  def test_storage_cleanup_apply_requires_preview_token_and_returns_only_aggregates
    in_tmpdir do |home|
      data_dir = File.join(home, "product-data")
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => data_dir }
      _setup_out, setup_err, setup_status = run_cli(
        "setup", "--workspace-root", home, env: env
      )
      assert setup_status.success?, setup_err
      FileUtils.mkdir_p(File.join(home, ".Trash"))
      candidate = File.join(data_dir, "logs", "daily.out.log")
      FileUtils.mkdir_p(File.dirname(candidate))
      File.open(candidate, "wb") { |file| file.write("x" * 1024 * 1024) }
      old = Time.now - (45 * 86_400)
      File.utime(old, old, candidate)

      preview_out, preview_err, preview_status = run_cli(
        "storage", "cleanup", "--dry-run", "--older-than", "30",
        "--min-size", "1", "--json", env: env
      )
      assert preview_status.success?, preview_err
      token = JSON.parse(preview_out).fetch("token")

      stdout, stderr, status = run_cli(
        "storage", "cleanup", "--apply", token, "--older-than", "30",
        "--min-size", "1", "--json", env: env
      )

      assert status.success?, stderr
      payload = JSON.parse(stdout)
      assert_equal "moved_to_trash", payload.fetch("status")
      assert_equal 1, payload.fetch("moved_files")
      refute payload.key?("trash_path_for_test")
      refute_includes stdout, "daily.out.log"
      refute_includes stdout, home
      refute File.exist?(candidate)
      assert File.file?(File.join(data_dir, "reports", "latest-cleanup.json"))
      assert_empty stderr
    end
  end

  def test_storage_cleanup_apply_rejects_malformed_token
    in_tmpdir do |home|
      data_dir = File.join(home, "product-data")
      _stdout, stderr, status = run_cli(
        "storage", "cleanup", "--apply", "NOT-A-TOKEN", "--json",
        env: { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => data_dir }
      )

      assert_equal 2, status.exitstatus
      assert_includes stderr, "64 lowercase hexadecimal"
      refute File.exist?(data_dir)
    end
  end

  def test_usage_error_exits_two
    _stdout, stderr, status = run_cli("doctor", "--not-a-real-flag")
    assert_equal 2, status.exitstatus
    assert_includes stderr, "Usage"
  end

  def test_setup_rejects_missing_workspace_root
    in_tmpdir do |dir|
      missing = File.join(dir, "missing")
      _stdout, stderr, status = run_cli(
        "setup", "--workspace-root", missing,
        env: { "AI_OPTIMIZER_DATA_DIR" => File.join(dir, "data") }
      )
      assert_equal 2, status.exitstatus
      assert_includes stderr, "workspace root"
      refute File.exist?(File.join(dir, "data", "config.json"))
    end
  end

  def test_canonical_environment_variable_takes_precedence_over_legacy_name
    in_tmpdir do |dir|
      canonical = File.join(dir, "canonical-data")
      legacy = File.join(dir, "legacy-data")
      _stdout, stderr, status = run_cli(
        "setup", "--workspace-root", dir,
        env: {
          "AI_ENV_OPTIMIZER_DATA_DIR" => canonical,
          "AI_OPTIMIZER_DATA_DIR" => legacy
        }
      )

      assert status.success?, stderr
      assert File.file?(File.join(canonical, "config.json"))
      refute File.exist?(legacy)
    end
  end

  def test_storage_and_preview_work_with_the_symlinked_desktop_cache_layout
    in_tmpdir do |home|
      app = File.join(home, "Library", "Application Support", "Claude")
      FileUtils.mkdir_p(File.join(app, "Cache.noindex"))
      File.symlink("Cache.noindex", File.join(app, "Cache"))
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data") }

      [%w[storage --json], %w[storage cleanup --dry-run --json]].each do |arguments|
        _stdout, stderr, status = run_cli(*arguments, env: env)
        assert_equal 0, status.exitstatus, stderr
      end

      old = File.join(app, "Cache.noindex", "old")
      File.binwrite(old, "x" * 1024 * 1024)
      File.utime(Time.now - 90 * 86_400, Time.now - 90 * 86_400, old)
      stdout, stderr, = run_cli("storage", "cleanup", "--dry-run", "--min-size", "1", "--json", env: env)
      assert_equal 1, JSON.parse(stdout).fetch("summary").fetch("candidate_files"), stderr
    end
  end

  def test_an_interrupted_command_prints_no_backtrace
    stderr = StringIO.new
    env = Object.new
    env.define_singleton_method(:[]) { |_name| raise Interrupt }
    assert_equal 130, AIOptimizer::CLI.start(["doctor"], stdout: StringIO.new, stderr: stderr, env: env)
    assert_empty stderr.string
  end

  def test_storage_with_an_unreadable_folder_is_unknown_and_exits_one
    in_tmpdir do |home|
      locked = File.join(home, ".codex", "sessions", "private-name")
      FileUtils.mkdir_p(locked)
      File.chmod(0, locked)
      stdout, _stderr, status = run_cli("storage", env: { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data") })

      assert_equal 1, status.exitstatus
      assert_includes stdout, "[UNKNOWN] codex.sessions"
      assert_includes stdout, "docs/troubleshooting.md"
      refute_includes stdout, "private-name"
    ensure
      File.chmod(0o700, locked)
    end
  end

  def test_maintenance_claims_a_fresh_directory_and_refuses_an_unowned_one
    in_tmpdir do |home|
      fresh = File.join(home, "fresh")
      _stdout, stderr, = run_cli("run-maintenance", env: { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => fresh })
      assert File.file?(File.join(fresh, "state-manifest.json")), stderr
      assert File.file?(File.join(fresh, "reports", "latest-run.json"))

      unowned = File.join(home, "unowned")
      FileUtils.mkdir_p(unowned)
      File.write(File.join(unowned, "keep"), "mine")
      _stdout, _stderr, status = run_cli("run-maintenance", env: { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => unowned })
      refute status.success?
      assert_equal ["keep"], Dir.children(unowned)
    end
  end

  def test_unschedule_succeeds_when_saved_configuration_is_damaged
    in_tmpdir do |home|
      data = File.join(home, "data")
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => data,
              "AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR" => File.join(home, "agents") }
      run_cli("setup", "--workspace-root", home, env: env)
      File.write(File.join(data, "config.json"), "{broken")

      stdout, stderr, status = run_cli("unschedule", env: env)
      assert_equal 0, status.exitstatus, stderr
      assert_includes stdout, "Schedule removed."
      assert_includes stderr, "could not be updated"
      assert_equal "{broken", File.read(File.join(data, "config.json"))
    end
  end

  def test_diagnostics_write_nothing
    in_tmpdir do |home|
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data") }
      FileUtils.mkdir_p(File.join(home, ".claude"))
      before = Dir.glob(File.join(home, "**", "*"), File::FNM_DOTMATCH).sort
      ["doctor", "agent-context", "storage", "report"].each { |command| run_cli(command, env: env) }
      run_cli("scan", "--workspace-root", home, env: env)
      assert_equal before, Dir.glob(File.join(home, "**", "*"), File::FNM_DOTMATCH).sort
    end
  end

  def test_usage_errors_do_not_repeat_the_input
    [["/private/customer"], ["doctor", "--/private/customer"], ["storage", "cleanup", "--min-size", "/private/customer"]].each do |arguments|
      _stdout, stderr, status = run_cli(*arguments)
      assert_equal 2, status.exitstatus
      refute_includes stderr, "customer"
    end
  end

  def report_env(home, receipt)
    data = File.join(home, "data")
    FileUtils.mkdir_p(File.join(data, "reports"))
    File.write(File.join(data, "reports", "latest-run.json"), JSON.generate(receipt))
    { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => data }
  end

  VALID_RECEIPT = {
    "schema_version" => 1, "product" => "ai-optimizer", "generated_at" => "2026-08-23T01:00:00Z",
    "status" => "passed", "exit_code" => 0, "summary" => { "pass" => 1 }
  }.freeze

  def test_report_prints_only_a_receipt_this_product_could_have_written
    in_tmpdir do |home|
      stdout, stderr, status = run_cli("report", "--json", env: report_env(home, VALID_RECEIPT))
      assert_equal [0, VALID_RECEIPT], [status.exitstatus, JSON.parse(stdout)], stderr

      [{ "private" => "secret" }, { "exit_code" => 3 }, { "status" => "secret" }, { "summary" => { "secret" => 1 } }].each do |change|
        stdout, stderr, status = run_cli("report", "--json", env: report_env(home, VALID_RECEIPT.merge(change)))
        assert_equal 3, status.exitstatus
        refute_includes stdout + stderr, "secret"
      end

      env = report_env(home, VALID_RECEIPT)
      File.rename(File.join(home, "data", "reports"), File.join(home, "elsewhere"))
      File.symlink(File.join(home, "elsewhere"), File.join(home, "data", "reports"))
      _stdout, _stderr, status = run_cli("report", "--json", env: env)
      assert_equal 3, status.exitstatus
    end
  end

  def test_maintenance_adopts_state_left_by_a_scheduled_run_before_setup
    in_tmpdir do |home|
      env = report_env(home, VALID_RECEIPT)
      _stdout, stderr, status = run_cli("run-maintenance", env: env)
      assert_includes [0, 1], status.exitstatus, stderr
      assert File.file?(File.join(home, "data", "state-manifest.json"))
    end
  end

  def test_damaged_configuration_is_neither_printed_nor_scheduled
    in_tmpdir do |home|
      agents = File.join(home, "agents")
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data"), "AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR" => agents }
      run_cli("setup", "--workspace-root", home, env: env)
      File.write(File.join(home, "data", "config.json"), '{x "workspace_root": "/Volumes/Customer"}')

      _stdout, stderr, status = run_cli("schedule", env: env)
      assert_equal 3, status.exitstatus
      refute_includes stderr, "Customer"
      refute File.exist?(agents)
    end
  end

  def test_unschedule_does_not_create_state
    in_tmpdir do |home|
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data"),
              "AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR" => File.join(home, "agents") }
      _stdout, stderr, status = run_cli("unschedule", env: env)
      assert_equal 0, status.exitstatus, stderr
      assert_empty Dir.children(home)
    end
  end

  def test_text_preview_lists_sources_and_an_expired_token_exits_three
    in_tmpdir do |home|
      candidate = File.join(home, "Library", "Application Support", "Claude", "Cache", "private-entry")
      FileUtils.mkdir_p(File.dirname(candidate))
      File.write(candidate, "x" * 1024 * 1024)
      old = Time.now - (45 * 86_400)
      File.utime(old, old, candidate)
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data") }

      stdout, = run_cli("storage", "cleanup", "--min-size", "1", env: env)
      assert_match(/^  claude\.app_cache: 1 files, \d+ allocated bytes$/, stdout)
      refute_includes stdout, "private-entry"

      _stdout, stderr, status = run_cli("storage", "cleanup", "--apply", "0" * 64, "--min-size", "1", env: env)
      assert_equal 3, status.exitstatus
      assert_includes stderr, "run --dry-run again"
      assert File.exist?(candidate)
    end
  end

  def test_paths_outside_home_and_unknown_accounts_are_not_printed
    in_tmpdir do |dir|
      home = File.join(dir, "home")
      FileUtils.mkdir_p([home, File.join(dir, "Customer")])
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data") }
      stdout, stderr, status = run_cli("setup", "--workspace-root", File.join(dir, "Customer"), env: env)
      assert status.success?, stderr
      refute_includes stdout, "Customer"

      env["AI_ENV_OPTIMIZER_DATA_DIR"] = File.join(dir, "Customer", "state")
      FileUtils.mkdir_p(File.join(home, "Secret"))
      stdout, stderr, status = run_cli("setup", "--workspace-root", File.join(home, "Secret"), env: env)
      assert status.success?, stderr
      refute_match(/Customer|Secret/, stdout)

      _stdout, stderr, status = run_cli("scan", "--workspace-root", "~no-such-customer/work", env: env)
      assert_equal 2, status.exitstatus
      refute_includes stderr, "no-such-customer"
    end
  end

  def test_text_report_includes_storage_health
    in_tmpdir do |home|
      receipt = VALID_RECEIPT.merge("storage" => { "status" => "warning", "unknown_sources" => 2 })
      stdout, = run_cli("report", env: report_env(home, receipt))
      assert_includes stdout, "Storage: warning, 2 unknown locations"
    end
  end

  def test_a_home_with_a_trailing_slash_is_still_shortened
    assert_equal "~/file", AIOptimizer::Redactor.scrub("/home/private/file", home: "/home/private/")
    assert_equal "/usr/bin", AIOptimizer::Redactor.scrub("/usr/bin", home: "/")
  end

  def test_running_setup_again_keeps_saved_choices
    in_tmpdir do |dir|
      env = { "HOME" => dir, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(dir, "data") }
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      saved = { "schedule" => { "enabled" => true, "hour" => 22, "minute" => 5 }, "storage" => { "warning_bytes" => 5 } }
      config.save(config.defaults.merge(saved))
      _stdout, stderr, status = run_cli("setup", "--workspace-root", dir, env: env)
      assert status.success?, stderr
      assert_equal saved, config.load.slice("schedule", "storage")

      custom = File.join(dir, "custom")
      Dir.mkdir(custom)
      run_cli("setup", "--workspace-root", custom, env: env)
      _stdout, stderr, status = run_cli("setup", env: env)
      assert status.success?, stderr
      assert_equal custom, config.load.fetch("workspace_root")

      Dir.rmdir(custom) # such as an unmounted volume
      _stdout, _stderr, status = run_cli("setup", env: env)
      assert_equal 2, status.exitstatus
      assert_equal custom, config.load.fetch("workspace_root")
    end
  end

  def test_saved_workspace_of_an_unknown_account_does_not_stop_doctor
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      config.save(config.defaults.merge("workspace_root" => "~no-such-customer/work"))
      stdout, _stderr, status = run_cli("doctor", "--json", env: { "HOME" => dir, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(dir, "data") })
      assert_equal 1, status.exitstatus
      assert_equal "fail", JSON.parse(stdout).fetch("findings").find { |item| item.fetch("id") == "product.config" }.fetch("status")
      refute_includes stdout, "no-such-customer"
    end
  end

  def test_preview_with_nothing_to_clean_offers_no_command
    in_tmpdir do |dir|
      stdout, stderr, status = run_cli("storage", "cleanup", "--dry-run", env: { "HOME" => dir })
      assert status.success?, stderr
      assert_includes stdout, "Nothing is eligible for cleanup."
      refute_includes stdout, "--apply"
    end
  end

  def test_report_shows_changes_since_the_previous_run
    in_tmpdir do |dir|
      reports = File.join(dir, "reports")
      FileUtils.mkdir_p(reports)
      receipt = { "schema_version" => 1, "product" => "ai-env-optimizer", "summary" => {},
                  "status" => "passed", "generated_at" => "2026-08-24T01:00:00Z", "exit_code" => 0,
                  "problems" => { "a.new" => "warn" }, "changes" => { "new" => ["a.new"], "worsened" => [], "resolved" => ["a.gone"] } }
      environment = { "HOME" => dir, "AI_ENV_OPTIMIZER_DATA_DIR" => dir }
      File.write(File.join(reports, "latest-run.json"), JSON.generate(receipt))
      stdout, = run_cli("report", env: environment)
      assert_includes stdout, "Open problems: a.new (warn)"
      assert_includes stdout, "New: a.new"
      assert_includes stdout, "Worse: none"
      assert_includes stdout, "Resolved: a.gone"

      [{ "problems" => { "/Users/private" => "warn" } }, { "problems" => { "a.new" => "private" } }, { "problems" => [] },
       { "changes" => { "new" => ["/Users/private"], "worsened" => [], "resolved" => [] } }, { "reason" => "/Users/private" }, { "changes" => { "new" => [] } }].each do |damage|
        File.write(File.join(reports, "latest-run.json"), JSON.generate(receipt.merge(damage)))
        stdout, stderr, status = run_cli("report", env: environment)
        assert_equal 3, status.exitstatus, damage.inspect
        refute_includes stdout + stderr, "private"
      end

      File.write(File.join(reports, "latest-run.json"), JSON.generate(receipt.reject { |key, _| %w[problems changes].include?(key) }))
      stdout, _stderr, status = run_cli("report", env: environment)
      assert status.success?
      refute_includes stdout, "New:"
    end
  end

  def test_report_keeps_showing_the_last_completed_run_after_a_skipped_one
    in_tmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "reports", "history"))
      receipt = { "schema_version" => 1, "product" => "ai-env-optimizer", "summary" => {}, "exit_code" => 0 }
      completed = receipt.merge("status" => "passed", "generated_at" => "2026-08-24T01:00:00Z",
                                "storage" => { "status" => "warning", "unknown_sources" => 2 },
                                "problems" => { "a.open" => "warn" }, "changes" => nil)
      skipped = receipt.merge("status" => "skipped_outside_window", "generated_at" => "2026-08-24T12:00:00Z")
      File.write(File.join(dir, "reports", "history", "run-20260824T010000Z.json"), JSON.generate(completed))
      File.write(File.join(dir, "reports", "latest-run.json"), JSON.generate(skipped))
      environment = { "HOME" => dir, "AI_ENV_OPTIMIZER_DATA_DIR" => dir }

      stdout, = run_cli("report", env: environment)
      assert_includes stdout, "Latest maintenance: skipped_outside_window"
      assert_includes stdout, "Last completed run: 2026-08-24T01:00:00Z, passed\nStorage: warning, 2 unknown locations"
      assert_includes stdout, "Open problems: a.open (warn)"
      stdout, = run_cli("report", "--json", env: environment)
      assert_equal skipped.merge("last_completed" => completed), JSON.parse(stdout)

      incomplete = skipped.merge("status" => "unknown", "exit_code" => 3, "reason" => "Errno::EACCES")
      File.write(File.join(dir, "reports", "latest-run.json"), JSON.generate(incomplete))
      stdout, _stderr, status = run_cli("report", env: environment)
      assert_equal 3, status.exitstatus
      assert_includes stdout, "Reason: Errno::EACCES\nLast completed run: 2026-08-24T01:00:00Z, passed"

      File.write(File.join(dir, "reports", "latest-run.json"), JSON.generate(skipped))
      File.chmod(0, File.join(dir, "reports", "history"))
      stdout, _stderr, status = run_cli("report", env: environment)
      json = JSON.parse(run_cli("report", "--json", env: environment).first)
      File.chmod(0o700, File.join(dir, "reports", "history"))
      assert_equal 0, status.exitstatus
      assert_includes stdout, "Latest maintenance: skipped_outside_window"
      assert_includes stdout, "Last completed run: the stored receipts could not be read"
      assert_equal skipped.merge("last_completed_unreadable" => true), json

      # A completed 0.4.0 run is newer than the history that 0.5.0 left behind.
      File.write(File.join(dir, "reports", "latest-run.json"), JSON.generate(skipped.merge("status" => "passed")))
      refute_includes run_cli("report", env: environment).first, "Last completed run"
    end
  end

  def evening_cli(home, notices, data_dir: File.join(home, "data"))
    cli = AIOptimizer::CLI.new(stdout: StringIO.new, stderr: StringIO.new,
                               env: { "HOME" => home, "PATH" => "/usr/bin:/bin", "AI_ENV_OPTIMIZER_DATA_DIR" => data_dir })
    cli.define_singleton_method(:send_notification) { |message| notices << message }
    cli
  end

  def test_evening_run_finds_user_tools_and_notifies_when_one_breaks
    in_tmpdir do |home|
      tool = File.join(home, ".local", "bin", "graphify")
      FileUtils.mkdir_p(File.dirname(tool))
      File.write(tool, "#!/usr/bin/env graph-runtime\n")
      File.write(File.join(File.dirname(tool), "graph-runtime"), "#!/bin/sh\necho graphify 1.0\n")
      File.chmod(0o755, tool, File.join(File.dirname(tool), "graph-runtime"))
      notices = []
      reports = AIOptimizer::Scheduler.stub(:inside_window?, true) do
        Array.new(2) do |run|
          File.delete(File.join(File.dirname(tool), "graph-runtime")) if run == 1
          Time.stub(:now, Time.at(1_800_000_000 + run)) { evening_cli(home, notices).run(["run-maintenance"]) }
          JSON.parse(File.read(File.join(home, "data", "reports", "latest-run.json")))
        end
      end

      refute reports.first.fetch("problems").key?("tools.graphify.present")
      assert_equal ["tools.graphify.present"], reports.last.fetch("changes").fetch("new")
      assert_equal ["New: tools.graphify.present. Run ai-env-optimizer report."], notices
    end
  end

  def test_evening_run_without_a_workspace_root_does_not_scan_the_folder_launchd_starts_in
    in_tmpdir do |home|
      receipts = [nil, "git"].map do |folder|
        FileUtils.mkdir_p(File.join(home, folder)) if folder
        calls = []
        AIOptimizer::Scheduler.stub(:inside_window?, true) do
          AIOptimizer::Scanner.stub(:new, ->(_context) { calls << :scan; Struct.new(:run).new(AIOptimizer::Report.new([])) }) do
            evening_cli(home, []).run(["run-maintenance"])
          end
        end
        calls
      end
      assert_equal [[], [:scan]], receipts
    end
  end

  def test_evening_run_with_damaged_configuration_does_not_scan_the_folder_launchd_starts_in
    in_tmpdir do |home|
      config = AIOptimizer::Config.new(data_dir: File.join(home, "data"))
      config.save(config.defaults)
      damage = [-> { File.write(config.path, "{") }, -> { File.delete(config.path); File.symlink("/dev/null", config.path) }]
      damage.each do |change|
        change.call
        FileUtils.rm_rf(File.join(home, "data", "reports"))
        AIOptimizer::Scheduler.stub(:inside_window?, true) do
          AIOptimizer::Scanner.stub(:new, ->(_context) { flunk "the workspace was scanned" }) do
            evening_cli(home, []).run(["run-maintenance"])
          end
        end
        assert_equal "failed", AIOptimizer::Maintenance.latest_receipt(File.join(home, "data")).fetch("status")
      end
    end
  end

  def test_weekly_disk_preview_in_the_evening_never_moves_anything
    in_tmpdir do |dir|
      home = File.realpath(dir)
      cache = File.join(home, "Library", "Caches", "example")
      tool = File.join(home, ".local", "bin", "mole")
      FileUtils.mkdir_p([cache, File.join(home, ".Trash"), File.dirname(tool)])
      File.write(tool, <<~SCRIPT)
        #!/bin/sh
        [ "$1" = --version ] && { echo "Mole version 1.77.0"; exit; }
        mkdir -p "$HOME/.config/mole" && printf '=== Browsers ===\\n%s  # 6GB\\n' "$HOME/Library/Caches/example" > "$HOME/.config/mole/clean-list.txt"
      SCRIPT
      File.chmod(0o755, tool)
      config = AIOptimizer::Config.new(data_dir: File.join(home, "data"), default_workspace_root: home)
      config.save(config.defaults.merge("weekly_disk_preview" => true))
      AIOptimizer::Scheduler.stub(:inside_window?, true) { evening_cli(home, []).run(["run-maintenance"]) }
      receipt = AIOptimizer::Maintenance.latest_receipt(File.join(home, "data"))
      assert_equal ["complete", 6 * 1000**3], receipt.fetch("disk").values_at("status", "reclaimable_bytes")
      assert_equal "warn", receipt.fetch("problems").fetch("disk.reclaimable")
      assert File.directory?(cache)
      assert_empty Dir.children(File.join(home, ".Trash"))
    end
  end

  def test_report_does_not_count_locations_when_storage_could_not_be_measured
    in_tmpdir do |home|
      data = File.join(home, "data")
      AIOptimizer::Scheduler.stub(:inside_window?, true) do
        AIOptimizer::Maintenance.new(data_dir: data, doctor: -> { AIOptimizer::Report.new([]) }, storage: -> { raise "private" }).run
      end
      out, = run_cli("report", env: { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => data })
      assert_includes out, "Storage: unknown, it could not be measured"

      { -> { { "items" => 2, "reclaimable_bytes" => 6 * 1000**3, "unknown_sizes" => 1 } } => ["about 6.0 GB can go", "Size unknown for 1 item"],
        -> { raise "private" } => ["could not complete"] }.each do |disk, texts|
        FileUtils.rm_rf(File.join(data, "reports"))
        AIOptimizer::Scheduler.stub(:inside_window?, true) do
          AIOptimizer::Maintenance.new(data_dir: data, doctor: -> { AIOptimizer::Report.new([]) }, disk: disk).run
        end
        out, = run_cli("report", env: { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => data })
        texts.each { |text| assert_includes out, text }
      end
    end
  end

  def test_setup_saves_and_keeps_the_choices_for_an_unattended_mac
    in_tmpdir do |home|
      env = { "HOME" => home, "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data") }
      saved_only = lambda do |*flags|
        _out, error, status = run_cli("setup", *flags, env: env)
        assert status.success?, error
        JSON.parse(File.read(File.join(home, "data", "config.json"))).values_at("unattended", "weekly_disk_preview")
      end
      saved = ->(*flags) { saved_only.call("--workspace-root", home, *flags) }
      assert_equal [false, false], saved.call
      assert_equal [true, true], saved.call("--unattended", "--weekly-disk-preview")
      assert_equal [true, true], saved.call
      restart = lambda do
        JSON.parse(run_cli("doctor", "--json", env: env).first).fetch("findings").find { |item| item["id"] == "host.restart" }.fetch("status")
      end
      refute_equal "info", restart.call
      assert_equal [false, true], saved.call("--no-unattended")
      assert_equal "info", restart.call

      # A saved folder on a volume that is not mounted does not block the other choices.
      config = File.join(home, "data", "config.json")
      File.write(config, JSON.generate(JSON.parse(File.read(config)).merge("workspace_root" => "/Volumes/not-mounted")))
      assert_equal [false, false], saved_only.call("--no-weekly-disk-preview")
      assert_equal "/Volumes/not-mounted", JSON.parse(File.read(config)).fetch("workspace_root")
      assert_equal 2, run_cli("setup", env: env).last.exitstatus
    end
  end

  def test_disk_command_previews_and_needs_a_token_to_move
    in_tmpdir do |dir|
      home = File.realpath(dir)
      cache = File.join(home, "Library", "Caches", "example")
      FileUtils.mkdir_p([cache, File.join(home, ".Trash"), File.join(home, "bin")])
      tool = File.join(home, "bin", "mole")
      File.write(tool, <<~SCRIPT)
        #!/bin/sh
        [ "$1" = --version ] && { echo "Mole version 1.77.0"; exit; }
        mkdir -p "$HOME/.config/mole" && printf '=== Test ===\\n%s  # 1.5GB\\n' "$HOME/Library/Caches/example" > "$HOME/.config/mole/clean-list.txt"
      SCRIPT
      File.chmod(0o755, tool)
      env = { "HOME" => home, "PATH" => "#{home}/bin:/usr/bin:/bin", "AI_ENV_OPTIMIZER_DATA_DIR" => File.join(home, "data") }
      out, error, status = run_cli("disk", env: env)
      assert status.success?, error
      assert_includes out, "about 1.5 GB in 1 item. Nothing was moved."
      assert_includes out, "disk-preview.json in your data folder"
      refute_includes out, home
      assert File.directory?(cache)

      assert_equal 2, run_cli("disk", "--apply", "yes", env: env).last.exitstatus
      assert_equal 3, run_cli("disk", "--apply", "0" * 64, env: env).last.exitstatus
      out, error, status = run_cli("disk", "--apply", out[/[0-9a-f]{64}/], "--json", env: env)
      assert status.success?, error
      assert_equal ["moved_to_trash", 1], JSON.parse(out).values_at("status", "moved_items")
      refute File.exist?(cache)
    end
  end

  def test_evening_run_that_cannot_start_or_save_notifies_once
    in_tmpdir do |home|
      unowned = File.join(home, "unowned")
      FileUtils.mkdir_p(unowned)
      File.write(File.join(unowned, "notes"), "private")
      notices = []
      assert_raises(AIOptimizer::OwnershipError) { evening_cli(home, notices, data_dir: unowned).run(["run-maintenance"]) }
      assert_equal 1, notices.length
      assert_includes notices.first, "could not complete"
      refute_includes notices.first, home
    end
  end

  def test_notification_text_is_an_argument_of_a_valid_script
    runner = Object.new
    calls = []
    runner.define_singleton_method(:run) { |argv, **_options| calls << argv }
    AIOptimizer::CommandRunner.stub(:new, runner) do
      AIOptimizer::CLI.new(stdout: StringIO.new, stderr: StringIO.new, env: { "HOME" => Dir.home }).send(:send_notification, "New: a.new.")
    end
    program, *script, message = calls.fetch(0)
    assert_equal ["/usr/bin/osascript", "New: a.new."], [program, message]
    in_tmpdir { |dir| assert system("/usr/bin/osacompile", "-o", File.join(dir, "check.scpt"), *script) }
  end

  def test_scheduled_maintenance_searches_user_tool_directories
    in_tmpdir do |dir|
      bin = File.join(dir, ".local", "bin")
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "graphify"), "#!/usr/bin/env graph-runtime\n")
      File.write(File.join(bin, "graph-runtime"), "#!/bin/sh\necho graphify 1.0\n")
      File.chmod(0o755, *%w[graphify graph-runtime].map { |name| File.join(bin, name) })
      cli = AIOptimizer::CLI.new(stdout: StringIO.new, stderr: StringIO.new,
                                 env: { "HOME" => dir, "PATH" => "/usr/bin:/bin", "AI_ENV_OPTIMIZER_DATA_DIR" => dir })

      assert_empty cli.send(:build_context, nil).executable_paths("graphify")
      context = cli.send(:build_context, nil, path: cli.send(:maintenance_path))
      assert_equal File.join(bin, "graphify"), context.executable_paths("graphify").first
      assert_equal "graphify 1.0\n", context.runner.run([File.join(bin, "graphify"), "--version"]).stdout
    end
  end
end
