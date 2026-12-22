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
end
