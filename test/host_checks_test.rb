# frozen_string_literal: true

require_relative "test_helper"

class HostChecksTest < Minitest::Test
  PMSET = "/usr/bin/pmset -g custom"
  UPDATES = "/usr/bin/defaults read /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates"
  LOGIN = "/usr/bin/defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser"
  VAULT = "/usr/bin/fdesetup status"

  def result(stdout = "", status = 0, stderr = "")
    { stdout: stdout, stderr: stderr, status: status }
  end

  def unset
    result("", 1, "Error: Could not find key 'example' in domain 'example'.")
  end

  def power(sleep: 0, autorestart: 1)
    "Battery Power:\n sleep                9\nAC Power:\n displaysleep         10\n sleep                #{sleep}\n" \
      "#{" autorestart          #{autorestart}\n" if autorestart}"
  end

  def finding(check, home, results = {}, **options)
    context = AIOptimizer::CheckContext.new(
      home: home, data_dir: File.join(home, "data"), workspace_root: home, path: "",
      runner: TestSupport::FakeCommandRunner.new(results), platform: "darwin", architecture: "arm64",
      macos_version: "15.6", **options
    )
    check.new(context).call.first
  end

  def launch_agent(home, name, label:, keys: [], state: nil)
    path = File.join(home, "Library", "LaunchAgents", "#{name}.plist")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "fixture")
    extract = ->(key) { "/usr/bin/plutil -extract #{key} raw -o - #{path}" }
    missing = result("", 1, "error: No value at that key path or invalid key path")
    found = { extract.call("Label") => label ? result("#{label}\n") : missing, "/usr/bin/plutil -lint -s #{path}" => result("", label ? 0 : 1),
              extract.call("EnvironmentVariables") => keys.empty? ? missing : result(keys.join("\n") + "\n") }
    found["/bin/launchctl list #{label}"] = state ? result(state) : result("", 113)
    found
  end

  def test_restart_settings_are_a_problem_only_on_an_unattended_mac
    in_tmpdir do |home|
      risky = { PMSET => result(power(sleep: 1, autorestart: 0)), UPDATES => result("1\n"), LOGIN => unset, VAULT => result("FileVault is Off.\n") }
      assert_equal "info", finding(AIOptimizer::RestartCheck, home, risky).status

      found = finding(AIOptimizer::RestartCheck, home, risky, unattended: true)
      assert_equal "warn", found.status
      ["sleeps while on AC power", "stays off after a power failure", "installs macOS updates", "only once someone logs in"].each do |text|
        assert_includes found.detail, text
      end

      safe = { PMSET => result(power), UPDATES => result("0\n"), LOGIN => result("private-account\n"), VAULT => result("FileVault is Off.\n") }
      found = finding(AIOptimizer::RestartCheck, home, safe, unattended: true)
      assert_equal "pass", found.status
      assert_includes found.detail, "Automatic login is on"
      refute_includes found.to_h.to_s, "private-account"
    end
  end

  def test_power_settings_that_cannot_be_read_are_unknown_on_an_unattended_mac
    in_tmpdir do |home|
      assert_equal "unknown", finding(AIOptimizer::RestartCheck, home, { PMSET => result("", 1) }, unattended: true).status
      assert_equal "info", finding(AIOptimizer::RestartCheck, home, { PMSET => result("", 1) }).status
      laptop = finding(AIOptimizer::RestartCheck, home, { PMSET => result(power(autorestart: nil)), UPDATES => result("0\n") }, unattended: true)
      assert_equal "pass", laptop.status
      assert_includes laptop.detail, "does not report whether it restarts"
    end
  end

  def test_a_restart_setting_that_was_not_measured_is_said_to_be_unknown
    in_tmpdir do |home|
      known = { PMSET => result(power), UPDATES => result("0\n"), LOGIN => unset, VAULT => result("FileVault is Off.\n") }
      { { UPDATES => unset } => "updates by itself is not set", { UPDATES => result("", 124) } => "updates by itself could not be read",
        { VAULT => result("", 1) } => "FileVault status could not be read", { LOGIN => result("", 124) } => "Automatic login could not be read",
        { PMSET => result("AC Power:\n displaysleep         10\n") } => "Power settings could not be read", { UPDATES => result("\n") } => "updates by itself is not set",
        { VAULT => result("FileVault is On.\n") } => "must unlock the disk" }.each do |change, text|
        found = finding(AIOptimizer::RestartCheck, home, known.merge(change), unattended: true)
        assert_equal change.key?(UPDATES) || change.key?(PMSET) ? "unknown" : "pass", found.status
        detail = found.detail
        assert_includes detail, text
        refute_includes detail, "only once someone logs in" unless change.key?(UPDATES) || change.key?(PMSET)
      end
      assert_includes finding(AIOptimizer::RestartCheck, home, known.merge(LOGIN => result("\n")), unattended: true).detail, "only once someone logs in"
    end
  end

  def test_launch_agents_that_cannot_be_read_are_not_called_clean
    in_tmpdir do |home|
      damaged = launch_agent(home, "damaged", label: nil)
      assert_equal "unknown", finding(AIOptimizer::BackgroundJobsCheck, home, damaged).status
      found = finding(AIOptimizer::BillingCheck, home, damaged)
      assert_equal "warn", found.status
      assert_includes found.detail, "1 launch agent file could not be read"

      slow = launch_agent(home, "damaged", label: "private.slow", state: "{\n};\n")
      slow[slow.keys.find { |key| key.include?("EnvironmentVariables") }] = result("", 124)
      assert_equal "warn", finding(AIOptimizer::BillingCheck, home, slow).status
      found = finding(AIOptimizer::BackgroundJobsCheck, home, slow)
      assert_equal "unknown", found.status
      assert_includes found.detail, "0 of 0 loaded launch agents"
      assert_includes found.detail, "1 could not be checked"
    end
  end

  def test_launch_agents_that_cannot_be_listed_or_named_are_not_called_clean
    in_tmpdir do |home|
      secret = launch_agent(home, "secret", label: "private.token=[redacted]")
      assert_equal "unknown", finding(AIOptimizer::BackgroundJobsCheck, home, secret).status
      folder = File.join(home, "Library", "LaunchAgents")
      File.chmod(0o000, folder)
      assert_equal "unknown", finding(AIOptimizer::BackgroundJobsCheck, home).status
      found = finding(AIOptimizer::BillingCheck, home, environment_names: %w[CODEX_API_KEY])
      assert_includes found.detail, "Found in this environment: CODEX_API_KEY"
      assert_includes found.detail, "could not be read"
    ensure
      File.chmod(0o700, folder)
    end
  end

  def test_real_power_settings_are_understood
    output, = Open3.capture2("/usr/bin/pmset", "-g", "custom")
    skip "this Mac reports no AC sleep setting" unless output[/^AC Power:.*/m].to_s.match?(/^ *sleep +\d/)
    in_tmpdir do |home|
      context = Struct.new(:home, :runner, :unattended).new(home, AIOptimizer::CommandRunner.new, true)
      refute_includes AIOptimizer::RestartCheck.new(context).call.first.detail, "Power settings could not be read"
    end
  end

  def test_api_keys_are_found_by_name_in_every_place
    in_tmpdir do |home|
      assert_equal "pass", finding(AIOptimizer::BillingCheck, home, environment_names: %w[PATH OPENAI_API_KEY]).status

      agents = launch_agent(home, "job", label: "private.job", keys: %w[PATH CODEX_API_KEY])
      FileUtils.mkdir_p([File.join(home, ".claude"), File.join(home, ".gemini", "antigravity-cli")])
      File.write(File.join(home, ".claude", "settings.json"), JSON.generate("env" => { "ANTHROPIC_API_KEY" => "private-value" }))
      File.write(File.join(home, ".gemini", "antigravity-cli", "settings.json"), JSON.generate("modelProvider" => "gemini"))
      found = finding(AIOptimizer::BillingCheck, home, agents, environment_names: %w[ANTHROPIC_AUTH_TOKEN])
      assert_equal "warn", found.status
      ["this environment", "1 launch agent,", "Claude Code settings", "Antigravity settings", "ANTHROPIC_AUTH_TOKEN, CODEX_API_KEY"].each do |text|
        assert_includes found.detail, text
      end
      refute_match(/private/, found.to_h.to_s)
    end
  end

  def test_blank_keys_do_not_replace_a_login
    in_tmpdir do |home|
      FileUtils.mkdir_p(File.join(home, ".claude"))
      File.write(File.join(home, ".claude", "settings.json"), JSON.generate("env" => { "ANTHROPIC_API_KEY" => "" }, "apiKeyHelper" => ""))
      assert_equal "pass", finding(AIOptimizer::BillingCheck, home).status
    end
  end

  def test_provider_settings_that_cannot_be_read_are_not_called_clean
    in_tmpdir do |home|
      FileUtils.mkdir_p(File.join(home, ".claude"))
      ["{", "[]"].each do |text|
        File.write(File.join(home, ".claude", "settings.json"), text)
        found = finding(AIOptimizer::BillingCheck, home)
        assert_equal "warn", found.status
        assert_includes found.detail, "Claude Code settings could not be read"
      end
    end
  end

  def test_only_jobs_that_failed_and_stopped_are_counted
    in_tmpdir do |home|
      agents = launch_agent(home, "failed", label: "private.failed", state: "{\n\t\"LastExitStatus\" = 256;\n};\n")
               .merge(launch_agent(home, "restarted", label: "private.restarted", state: "{\n\t\"LastExitStatus\" = 256;\n\t\"PID\" = 12;\n};\n"))
               .merge(launch_agent(home, "stopped", label: "private.stopped", state: "{\n\t\"LastExitStatus\" = 15;\n};\n"))
               .merge(launch_agent(home, "idle", label: "private.idle", state: "{\n\t\"LastExitStatus\" = 9;\n};\n"))
               .merge(launch_agent(home, "fine", label: "private.fine", state: "{\n\t\"LastExitStatus\" = 0;\n};\n"))
               .merge(launch_agent(home, "own", label: AIOptimizer::Scheduler::LABEL, state: "{\n\t\"LastExitStatus\" = 256;\n};\n"))
               .merge(launch_agent(home, "unloaded", label: "private.unloaded"))
               .merge(launch_agent(home, "damaged", label: nil))
      found = finding(AIOptimizer::BackgroundJobsCheck, home, agents)
      assert_equal "warn", found.status
      assert_includes found.detail, "1 of 5 loaded launch agents"
      assert_includes found.detail, "1 could not be checked"
      refute_match(/private/, found.to_h.to_s)
      in_tmpdir { |empty| assert_equal "pass", finding(AIOptimizer::BackgroundJobsCheck, empty).status }
    end
  end

  # The STATUS column of the whole list is an exit code, or a signal below zero.
  def test_real_launchctl_reports_a_wait_status_for_one_job
    rows = Open3.capture2("/bin/launchctl", "list").first.lines.drop(1).map { |line| line.chomp.split("\t") }
    stopped = rows.select { |pid, status, _label| pid == "-" && status != "0" }.first(5)
    skip "no job on this Mac ended with an error" if stopped.empty?
    runner = AIOptimizer::CommandRunner.new
    check = AIOptimizer::BackgroundJobsCheck.new(Struct.new(:runner).new(runner))
    # One of them can start again between the two calls, but not all.
    assert(stopped.any? do |_pid, status, label|
      raw = runner.run(["/bin/launchctl", "list", label]).stdout[/"LastExitStatus" = (\d+);/, 1].to_i
      raw == (status.to_i.positive? ? status.to_i * 256 : -status.to_i) &&
        check.send(:state, label) == (%w[-9 -15].include?(status) ? :fine : :failed)
    end)
  end

  def test_launch_agent_values_never_leave_plutil
    in_tmpdir do |home|
      path = File.join(home, "Library", "LaunchAgents", "job.plist")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, <<~PLIST)
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Label</key><string>example.job</string>
        <key>EnvironmentVariables</key><dict><key>ANTHROPIC_API_KEY</key><string>private-value</string></dict></dict></plist>
      PLIST
      File.write(File.join(File.dirname(path), "no-label.plist"), '<?xml version="1.0"?><plist version="1.0"><dict/></plist>')
      File.write(File.join(File.dirname(path), "damaged.plist"), "<plist")
      context = Struct.new(:home, :runner).new(home, AIOptimizer::CommandRunner.new(home: home))
      assert_equal [[nil, nil], ["example.job", ["ANTHROPIC_API_KEY"]]], AIOptimizer::LaunchAgents.new(context).all.map(&:to_a)
    end
  end

  def test_login_files_open_to_other_accounts_warn
    in_tmpdir do |home|
      assert_equal "pass", finding(AIOptimizer::CredentialFilesCheck, home).status
      { ".codex" => "auth.json", ".codex-private" => "auth.json", ".claude" => ".credentials.json" }.each do |folder, name|
        FileUtils.mkdir_p(File.join(home, folder))
        File.write(File.join(home, folder, name), "private-token")
        File.chmod(0o600, File.join(home, folder, name))
      end
      found = finding(AIOptimizer::CredentialFilesCheck, home)
      assert_equal ["pass", true], [found.status, found.detail.start_with?("3 login files found; 0 with permissions")]

      File.symlink(File.join(home, ".codex"), File.join(home, ".codex-alias"))
      assert finding(AIOptimizer::CredentialFilesCheck, home).detail.start_with?("3 login files found")
      File.delete(File.join(home, ".codex-alias"))

      File.chmod(0o640, File.join(home, ".codex-private", "auth.json"))
      found = finding(AIOptimizer::CredentialFilesCheck, home)
      assert_equal "warn", found.status
      assert_includes found.detail, "1 with permissions for other accounts"
      refute_match(/private/, found.to_h.to_s)

      File.delete(File.join(home, ".codex", "auth.json"))
      Dir.mkdir(File.join(home, ".codex", "auth.json"), 0o700)
      assert_includes finding(AIOptimizer::CredentialFilesCheck, home).detail, "1 could not be checked"
      Dir.rmdir(File.join(home, ".codex", "auth.json"))
      File.symlink(File.join(home, "missing"), File.join(home, ".codex", "auth.json"))
      assert_includes finding(AIOptimizer::CredentialFilesCheck, home).detail, "1 could not be checked"
    end
  end

  def test_login_files_behind_an_access_list_or_a_closed_folder_are_not_called_private
    in_tmpdir do |home|
      path = File.join(home, ".codex", "auth.json")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "private-token")
      File.chmod(0o600, path)
      context = Struct.new(:home, :runner).new(home, AIOptimizer::CommandRunner.new(home: home))
      check = -> { AIOptimizer::CredentialFilesCheck.new(context).call.first }
      assert_equal "pass", check.call.status
      assert system("/bin/chmod", "+a", "everyone deny append", path)
      assert_equal "pass", check.call.status
      assert system("/bin/chmod", "+a", "user:#{Etc.getpwuid.name} allow read", path)
      assert_equal "pass", check.call.status
      assert system("/bin/chmod", "+a", "everyone allow read", path)
      assert_equal "warn", check.call.status
      assert_includes check.call.detail, "1 with permissions for other accounts"

      File.chmod(0o000, File.dirname(path))
      assert_equal "warn", check.call.status
      assert_includes check.call.detail, "0 login files found; 0 with permissions for other accounts or owned by one; 1 could not be checked"
    ensure
      File.chmod(0o700, File.join(home, ".codex"))
    end
  end

  def test_versions_with_a_published_fault_warn
    in_tmpdir do |home|
      tools = { "claude" => ["2.1.316 (Claude Code)", "2.1.317 (Claude Code)"], "codex" => ["codex-cli 0.130.9", "codex-cli 0.131.0"], "agy" => ["1.5.26", "1.5.27"] }
      tools.each_key { |name| File.write(File.join(home, name), "fixture") && File.chmod(0o755, File.join(home, name)) }
      statuses = [0, 1].map do |index|
        results = tools.map { |name, outputs| ["#{home}/#{name} --version", result("#{outputs[index]}\n")] }.to_h
        context = AIOptimizer::CheckContext.new(
          home: home, data_dir: File.join(home, "data"), workspace_root: home, path: home,
          runner: TestSupport::FakeCommandRunner.new(results), platform: "darwin", architecture: "arm64", macos_version: "15.6"
        )
        findings = AIOptimizer::ToolsCheck.new(context).call.select { |item| tools.key?(item.affects.first) }
        assert_equal(tools.values.map { |outputs| outputs[index][/\d+\.\d+\.\d+/] }, findings.map(&:detail))
        findings.map(&:status)
      end
      assert_equal [%w[warn] * 3, %w[pass] * 3], statuses
    end
  end

  def test_missing_optional_tools_are_informational
    in_tmpdir do |home|
      context = AIOptimizer::CheckContext.new(
        home: home, data_dir: File.join(home, "data"), workspace_root: home, path: "",
        runner: TestSupport::FakeCommandRunner.new, platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )
      statuses = AIOptimizer::ToolsCheck.new(context).call.map { |item| [item.id[/\.(\w+)\./, 1], item.status] }.to_h
      assert_equal({ "claude" => "warn", "codex" => "warn", "agy" => "info", "graphify" => "info", "claude_mem" => "info", "atk" => "info", "mole" => "info" }, statuses)
    end
  end

  def test_a_data_folder_inside_a_provider_folder_is_explained
    in_tmpdir do |home|
      statuses = [%w[.codex cache optimizer], %w[.codex custom state], %w[.codex-notes state]].map do |parts|
        context = AIOptimizer::CheckContext.new(
          home: home, data_dir: File.join(home, *parts), workspace_root: home, path: "",
          runner: TestSupport::FakeCommandRunner.new, platform: "darwin", architecture: "arm64", macos_version: "15.6"
        )
        AIOptimizer::ProductCheck.new(context).call.first.status
      end
      assert_equal %w[warn warn info], statuses

      config = AIOptimizer::Config.new(data_dir: File.join(home, ".codex", "custom", "state"))
      config.claim
      File.write(config.path, "{")
      context = AIOptimizer::CheckContext.new(
        home: home, data_dir: config.data_dir, workspace_root: home, path: "",
        runner: TestSupport::FakeCommandRunner.new, platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )
      assert_equal "fail", AIOptimizer::ProductCheck.new(context).call.first.status
    end
  end
end
