# frozen_string_literal: true

require "digest"
require_relative "test_helper"

class SchedulerTest < Minitest::Test
  LABEL = "io.github.nyldn.ai-optimizer.daily"
  PRINT = "/bin/launchctl print gui/501/#{LABEL}"

  def self.legacy_plist(*arguments, label: LABEL, extra: "")
    strings = arguments.map { |argument| "    <string>#{argument}</string>\n" }.join
    <<~PLIST
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>Label</key>
        <string>#{label}</string>
        <key>ProgramArguments</key>
        <array>
      #{strings}  </array>
      #{extra}</dict>
      </plist>
    PLIST
  end
  PREVIOUS = legacy_plist("/usr/local/bin/ai-optimizer", "run-maintenance")

  def test_default_evening_schedule_round_trip_is_exact_and_idempotent
    in_tmpdir do |dir|
      plist_path = File.join(dir, "LaunchAgents", "io.github.nyldn.ai-optimizer.daily.plist")
      runner = TestSupport::FakeCommandRunner.new(
        "/bin/launchctl print gui/501/io.github.nyldn.ai-optimizer.daily" => { status: 113, stdout: "", stderr: "not found" },
        "/bin/launchctl bootstrap gui/501 #{plist_path}" => { status: 0, stdout: "", stderr: "" },
        "/bin/launchctl bootout gui/501/io.github.nyldn.ai-optimizer.daily" => { status: 0, stdout: "", stderr: "" }
      )
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: File.join(dir, "LaunchAgents"),
        data_dir: File.join(dir, "data"),
        executable: "/usr/local/bin/ai-optimizer",
        uid: 501,
        runner: runner
      )

      scheduler.schedule(hour: 21, minute: 0)
      plist = File.read(scheduler.plist_path)
      assert_includes plist, "io.github.nyldn.ai-optimizer.daily"
      assert_includes plist, "<integer>21</integer>"
      refute_includes plist, "com.chris"
      wrapper_digest = Digest::SHA256.hexdigest("/usr/local/bin/ai-optimizer")[0, 12]
      wrapper_path = File.join(dir, "data", "bin", "ai-optimizer-maintenance-v1-#{wrapper_digest}")
      expected_program = %r{<key>ProgramArguments</key>\s*<array>\s*<string>#{Regexp.escape(wrapper_path)}</string>\s*</array>}
      assert_match expected_program, plist
      refute_includes plist, "AI_OPTIMIZER_EXECUTABLE"
      assert_includes plist, "AI_ENV_OPTIMIZER_DATA_DIR"
      refute_includes plist, "/usr/local/bin/ai-optimizer"
      assert_equal "#!/bin/sh\nexec '/usr/local/bin/ai-optimizer' run-maintenance\n", File.read(wrapper_path)
      assert_equal 0o700, File.stat(File.dirname(wrapper_path)).mode & 0o777
      assert_equal 0o700, File.stat(wrapper_path).mode & 0o777
      scheduler.schedule(hour: 21, minute: 0)
      assert File.file?(scheduler.plist_path)
      %w[daily.out.log daily.err.log].each do |name|
        log_path = File.join(dir, "data", "logs", name)
        assert File.file?(log_path)
        assert_equal 0o600, File.stat(log_path).mode & 0o777
      end
      scheduler.unschedule
      refute File.exist?(scheduler.plist_path)
    end
  end

  def test_schedule_secures_existing_logs_without_truncating_them
    in_tmpdir do |dir|
      agents = File.join(dir, "LaunchAgents")
      data_dir = File.join(dir, "data")
      log_dir = File.join(data_dir, "logs")
      FileUtils.mkdir_p(log_dir)
      log_path = File.join(log_dir, "daily.out.log")
      File.write(log_path, "retained receipt\n")
      File.chmod(0o644, log_path)
      plist_path = File.join(agents, "io.github.nyldn.ai-optimizer.daily.plist")
      runner = TestSupport::FakeCommandRunner.new(
        "/bin/launchctl print gui/501/io.github.nyldn.ai-optimizer.daily" => { status: 113, stdout: "", stderr: "not found" },
        "/bin/launchctl bootstrap gui/501 #{plist_path}" => { status: 0, stdout: "", stderr: "" }
      )
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: agents, data_dir: data_dir,
        executable: "/usr/local/bin/ai-optimizer", uid: 501, runner: runner
      )

      scheduler.schedule(hour: 21, minute: 0)

      assert_equal "retained receipt\n", File.read(log_path)
      assert_equal 0o600, File.stat(log_path).mode & 0o777
      assert_equal 0o600, File.stat(File.join(log_dir, "daily.err.log")).mode & 0o777
    end
  end

  def test_schedule_refuses_a_symlinked_log_file
    in_tmpdir do |dir|
      data_dir = File.join(dir, "data")
      log_dir = File.join(data_dir, "logs")
      FileUtils.mkdir_p(log_dir)
      external = File.join(dir, "external.log")
      File.write(external, "must remain unchanged\n")
      File.symlink(external, File.join(log_dir, "daily.out.log"))
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: File.join(dir, "agents"), data_dir: data_dir,
        executable: "/usr/local/bin/ai-optimizer", uid: 501,
        runner: TestSupport::FakeCommandRunner.new
      )

      assert_raises(AIOptimizer::OwnershipError) { scheduler.schedule(hour: 21, minute: 0) }
      assert_equal "must remain unchanged\n", File.read(external)
    end
  end

  def test_schedule_refuses_a_symlinked_maintenance_launcher
    in_tmpdir do |dir|
      data_dir = File.join(dir, "data")
      bin_dir = File.join(data_dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      external = File.join(dir, "external-launcher")
      File.write(external, "must remain unchanged\n")
      executable = "/usr/local/bin/ai-optimizer"
      wrapper_digest = Digest::SHA256.hexdigest(executable)[0, 12]
      wrapper_path = File.join(bin_dir, "ai-optimizer-maintenance-v1-#{wrapper_digest}")
      File.symlink(external, wrapper_path)
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: File.join(dir, "agents"), data_dir: data_dir,
        executable: executable, uid: 501,
        runner: TestSupport::FakeCommandRunner.new
      )

      assert_raises(AIOptimizer::OwnershipError) { scheduler.schedule(hour: 21, minute: 0) }
      assert_equal "must remain unchanged\n", File.read(external)
    end
  end

  def test_maintenance_launcher_executes_the_exact_configured_path
    in_tmpdir do |dir|
      agents = File.join(dir, "agents")
      executable_dir = File.join(dir, "tool's bin-José")
      FileUtils.mkdir_p(executable_dir)
      executable = File.join(executable_dir, "ai optimizer")
      File.write(executable, "#!/bin/sh\nprintf '%s' \"$1\"\n")
      File.chmod(0o700, executable)
      plist_path = File.join(agents, "io.github.nyldn.ai-optimizer.daily.plist")
      runner = TestSupport::FakeCommandRunner.new(
        "/bin/launchctl print gui/501/io.github.nyldn.ai-optimizer.daily" => { status: 113, stdout: "", stderr: "not found" },
        "/bin/launchctl bootstrap gui/501 #{plist_path}" => { status: 0, stdout: "", stderr: "" }
      )
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: agents, data_dir: File.join(dir, "data"),
        executable: executable, uid: 501, runner: runner
      )

      scheduler.schedule(hour: 21, minute: 0)
      scheduler.schedule(hour: 21, minute: 0)

      wrapper_digest = Digest::SHA256.hexdigest(executable)[0, 12]
      wrapper_path = File.join(dir, "data", "bin", "ai-optimizer-maintenance-v1-#{wrapper_digest}")
      stdout, stderr, status = Open3.capture3(wrapper_path)
      assert status.success?, stderr
      assert_equal "run-maintenance", stdout
    end
  end

  def test_schedule_refuses_a_drifted_maintenance_launcher
    in_tmpdir do |dir|
      data_dir = File.join(dir, "data")
      bin_dir = File.join(data_dir, "bin")
      FileUtils.mkdir_p(bin_dir)
      executable = "/usr/local/bin/ai-optimizer"
      wrapper_digest = Digest::SHA256.hexdigest(executable)[0, 12]
      wrapper_path = File.join(bin_dir, "ai-optimizer-maintenance-v1-#{wrapper_digest}")
      File.write(wrapper_path, "unowned content\n")
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: File.join(dir, "agents"), data_dir: data_dir,
        executable: executable, uid: 501,
        runner: TestSupport::FakeCommandRunner.new
      )

      assert_raises(AIOptimizer::OwnershipError) { scheduler.schedule(hour: 21, minute: 0) }
      assert_equal "unowned content\n", File.read(wrapper_path)
    end
  end

  def test_rejects_outside_window_without_explicit_override
    in_tmpdir do |dir|
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: File.join(dir, "agents"), data_dir: File.join(dir, "data"),
        executable: "/tmp/ai-optimizer", uid: 501,
        runner: TestSupport::FakeCommandRunner.new
      )
      assert_raises(AIOptimizer::UsageError) { scheduler.schedule(hour: 10, minute: 0) }
    end
  end

  def test_runtime_guard_writes_skip_receipt_outside_evening_window
    in_tmpdir do |dir|
      receipt = AIOptimizer::Maintenance.new(data_dir: dir, clock: -> { Time.local(2026, 8, 22, 10, 0, 0) }).run
      assert_equal "skipped_outside_window", receipt.fetch("status")
      assert_equal receipt, JSON.parse(File.read(File.join(dir, "reports", "latest-run.json")))
    end
  end

  def test_failed_bootout_preserves_previous_plist
    in_tmpdir do |dir|
      agents = File.join(dir, "LaunchAgents")
      FileUtils.mkdir_p(agents)
      plist_path = File.join(agents, "io.github.nyldn.ai-optimizer.daily.plist")
      previous = PREVIOUS
      File.write(plist_path, previous)
      runner = TestSupport::FakeCommandRunner.new(
        "/bin/launchctl print gui/501/io.github.nyldn.ai-optimizer.daily" => { status: 0, stdout: "\tpath = #{plist_path}\n", stderr: "" },
        "/bin/launchctl bootout gui/501/io.github.nyldn.ai-optimizer.daily" => { status: 5, stdout: "", stderr: "failed" }
      )
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: agents, data_dir: File.join(dir, "data"),
        executable: "/usr/local/bin/ai-optimizer", uid: 501, runner: runner
      )

      assert_raises(AIOptimizer::InternalError) { scheduler.schedule(hour: 21, minute: 0) }
      assert_equal previous, File.read(plist_path)
    end
  end

  def test_failed_bootstrap_restores_previous_plist
    in_tmpdir do |dir|
      agents = File.join(dir, "LaunchAgents")
      FileUtils.mkdir_p(agents)
      plist_path = File.join(agents, "io.github.nyldn.ai-optimizer.daily.plist")
      previous = PREVIOUS
      File.write(plist_path, previous)
      runner = TestSupport::FakeCommandRunner.new(
        "/bin/launchctl print gui/501/io.github.nyldn.ai-optimizer.daily" => { status: 113, stdout: "", stderr: "not loaded" },
        "/bin/launchctl bootstrap gui/501 #{plist_path}" => { status: 5, stdout: "", stderr: "failed" }
      )
      scheduler = AIOptimizer::Scheduler.new(
        launch_agents_dir: agents, data_dir: File.join(dir, "data"),
        executable: "/usr/local/bin/ai-optimizer", uid: 501, runner: runner
      )

      assert_raises(AIOptimizer::InternalError) { scheduler.schedule(hour: 21, minute: 0) }
      assert_equal previous, File.read(plist_path)
    end
  end

  def scheduler_in(dir, results, previous: PREVIOUS)
    agents = File.join(dir, "LaunchAgents")
    FileUtils.mkdir_p(agents)
    plist = File.join(agents, "#{LABEL}.plist")
    File.write(plist, previous) if previous
    results = { PRINT => { status: 0, stdout: "\tpath = #{plist}\n", stderr: "" } }.merge(results)
    AIOptimizer::Scheduler.new(
      launch_agents_dir: agents, data_dir: File.join(dir, "data"), executable: "/usr/local/bin/ai-optimizer",
      uid: 501, runner: TestSupport::FakeCommandRunner.new(results)
    )
  end

  def test_unknown_launchd_state_preserves_the_plist
    in_tmpdir do |dir|
      scheduler = scheduler_in(dir, PRINT => { status: 124, stdout: "", stderr: "", timed_out: true })

      assert_raises(AIOptimizer::InternalError) { scheduler.unschedule }
      assert_raises(AIOptimizer::InternalError) { scheduler.schedule }
      assert_equal PREVIOUS, File.read(scheduler.plist_path)
    end
  end

  def test_failed_reload_of_the_previous_schedule_is_reported
    in_tmpdir do |dir|
      plist = File.join(dir, "LaunchAgents", "#{LABEL}.plist")
      scheduler = scheduler_in(dir, "/bin/launchctl bootstrap gui/501 #{plist}" => { status: 5, stdout: "", stderr: "" })

      error = assert_raises(AIOptimizer::InternalError) { scheduler.schedule }
      assert_includes error.message, "could not be reloaded"
      assert_equal PREVIOUS, File.read(plist)
    end
  end

  def test_job_loaded_from_another_directory_is_never_booted_out
    in_tmpdir do |dir|
      ["\tpath = /elsewhere/LaunchAgents/#{LABEL}.plist\n", "\tpath = (submitted by app.1)\n", ""].each do |output|
        scheduler = scheduler_in(dir, PRINT => { status: 0, stdout: output, stderr: "" })

        # Neither stopped nor called absent, so an uninstall cannot leave it running unnoticed.
        assert_raises(AIOptimizer::OwnershipError) { scheduler.unschedule }
        assert_empty scheduler.runner.calls.select { |call| call.fetch(:argv).include?("bootout") }
        assert_equal PREVIOUS, File.read(scheduler.plist_path)
      end
    end
  end

  def test_data_directory_is_claimed_only_for_a_valid_request
    in_tmpdir do |dir|
      claimed = 0
      scheduler = scheduler_in(dir, PRINT => { status: 113, stdout: "", stderr: "" })
      assert_raises(AIOptimizer::UsageError) { scheduler.schedule(hour: 10) { claimed += 1 } }
      assert_equal 0, claimed
      scheduler.schedule { claimed += 1 }
      assert_equal 1, claimed
    end
  end

  def test_schedule_never_writes_through_a_link_at_a_temporary_name
    in_tmpdir do |dir|
      scheduler = scheduler_in(dir, PRINT => { status: 113, stdout: "", stderr: "" })
      target = File.join(dir, "unrelated")
      File.write(target, "keep")
      File.symlink(target, File.join(scheduler.launch_agents_dir, ".#{LABEL}.plist.tmp"))
      scheduler.schedule
      assert_equal "keep", File.read(target)

      name = ".#{LABEL}.#{Process.pid}.00000000.tmp"
      File.symlink(target, File.join(scheduler.launch_agents_dir, name))
      SecureRandom.stub(:hex, "00000000") { assert_raises(Errno::EEXIST) { scheduler.schedule } }
      assert_equal "keep", File.read(target)
    end
  end

  def test_unexpected_launchctl_error_is_not_read_as_unloaded
    in_tmpdir do |dir|
      scheduler = scheduler_in(dir, PRINT => { status: 5, stdout: "", stderr: "" })
      assert_raises(AIOptimizer::InternalError) { scheduler.unschedule }
      assert_equal PREVIOUS, File.read(scheduler.plist_path)
    end
  end

  def test_failed_rename_reloads_the_previous_job
    in_tmpdir do |dir|
      scheduler = scheduler_in(dir, {})
      scheduler.schedule
      current = File.read(scheduler.plist_path)
      calls = scheduler.runner.calls.length
      File.stub(:rename, ->(_from, _to) { raise Errno::EIO }) do
        error = assert_raises(AIOptimizer::InternalError) { scheduler.schedule(hour: 22) }
        assert_includes error.message, "previous schedule was restored"
      end
      assert_equal current, File.read(scheduler.plist_path)
      assert_equal %w[bootout bootstrap], scheduler.runner.calls.drop(calls).map { |call| call.fetch(:argv)[1] }.last(2)
    end
  end

  # Keeps launchd state so that each transition is checked, not only its command.
  class StatefulRunner < TestSupport::FakeCommandRunner
    attr_accessor :loaded, :lint_status

    def initialize
      super
      @plist = nil
    end

    def run(argv, **options)
      status = case argv[1]
               when "print" then loaded ? 0 : 113
               when "bootout" then loaded ? 0 : 3
               when "bootstrap" then loaded ? 5 : 0
               else lint_status || 0
               end
      self.loaded = argv[1] == "bootstrap" if %w[bootstrap bootout].include?(argv[1]) && status.zero?
      @plist = argv[3] if argv[1] == "bootstrap"
      @results = { argv.join(" ") => { status: status, stdout: "\tpath = #{@plist}\n", stderr: "" } }
      super
    end
  end

  def stateful_scheduler(dir)
    AIOptimizer::Scheduler.new(
      launch_agents_dir: File.join(dir, "agents"), data_dir: File.join(dir, "data"),
      executable: "/usr/local/bin/ai-optimizer", uid: 501, runner: StatefulRunner.new
    )
  end

  def test_replacing_and_removing_a_loaded_job_leaves_launchd_consistent
    in_tmpdir do |dir|
      scheduler = stateful_scheduler(dir)
      2.times { scheduler.schedule }
      assert_equal({ "label" => LABEL, "plist_present" => true, "loaded" => true }, scheduler.status)
      scheduler.unschedule
      assert_equal({ "label" => LABEL, "plist_present" => false, "loaded" => false }, scheduler.status)
    end
  end

  def test_plist_that_fails_validation_changes_nothing
    in_tmpdir do |dir|
      scheduler = stateful_scheduler(dir)
      scheduler.schedule
      current = File.read(scheduler.plist_path)
      scheduler.runner.lint_status = 1
      assert_raises(AIOptimizer::InternalError) { scheduler.schedule(hour: 22) }
      assert_equal [current, true], [File.read(scheduler.plist_path), scheduler.runner.loaded]
      assert_equal ["#{LABEL}.plist"], Dir.children(scheduler.launch_agents_dir)
    end
  end

  def test_lost_job_without_a_saved_plist_is_not_called_restored
    in_tmpdir do |dir|
      scheduler = scheduler_in(dir, { "/bin/launchctl bootstrap gui/501 #{File.join(dir, "LaunchAgents", "#{LABEL}.plist")}" => { status: 5, stdout: "", stderr: "" } }, previous: nil)
      error = assert_raises(AIOptimizer::InternalError) { scheduler.schedule }
      assert_includes error.message, "no saved schedule to restore"
    end
  end

  def test_ownership_words_inside_a_comment_prove_nothing
    in_tmpdir do |dir|
      unrelated = "<!-- #{PREVIOUS} --><key>Label</key><string>other</string>"
      scheduler = scheduler_in(dir, {}, previous: unrelated)
      assert_raises(AIOptimizer::OwnershipError) { scheduler.unschedule }
      assert_equal unrelated, File.read(scheduler.plist_path)
    end
  end

  def test_hard_linked_log_is_refused_without_changing_the_other_file
    in_tmpdir do |dir|
      scheduler = stateful_scheduler(dir)
      outside = File.join(dir, "outside")
      FileUtils.mkdir_p(File.join(dir, "data", "logs"))
      File.write(outside, "keep")
      File.chmod(0o644, outside)
      File.link(outside, File.join(dir, "data", "logs", "daily.out.log"))
      assert_raises(AIOptimizer::OwnershipError) { scheduler.schedule }
      assert_equal 0o644, File.stat(outside).mode & 0o777
    end
  end

  def test_job_is_recognized_through_another_spelling_of_its_path
    in_tmpdir do |dir|
      Dir.mkdir(File.join(dir, "real"))
      File.symlink(File.join(dir, "real"), File.join(dir, "link"))
      output = "\tpath = #{File.join(dir, "real", "LaunchAgents", "#{LABEL}.plist")}\n"
      scheduler = scheduler_in(File.join(dir, "link"), PRINT => { status: 0, stdout: output, stderr: "" })
      assert scheduler.status.fetch("loaded")
    end
  end

  def test_launch_agents_written_by_every_release_are_recognized
    [
      ["/opt/homebrew/bin/ai-optimizer", "run-maintenance"], # 0.1.0 to 0.1.3
      ["/usr/bin/env", "/opt/homebrew/bin/ai-optimizer", "run-maintenance"], # 0.1.4
      ["/Users/someone/data/bin/ai-optimizer-maintenance"], # 0.1.5
      ["/Users/someone/data/bin/ai-optimizer-maintenance-v1-0123456789ab"] # 0.1.6 and later
    ].each do |arguments|
      in_tmpdir do |dir|
        scheduler = scheduler_in(dir, { PRINT => { status: 113, stdout: "", stderr: "" } }, previous: self.class.legacy_plist(*arguments))
        scheduler.unschedule
        refute File.exist?(scheduler.plist_path)
      end
    end
  end

  def test_launch_agent_of_another_product_is_never_removed
    environment = "  <key>EnvironmentVariables</key>\n  <dict>\n    <key>Label</key>\n    <string>#{LABEL}</string>\n  </dict>\n"
    [
      self.class.legacy_plist("/usr/local/bin/ai-optimizer", "run-maintenance", label: "com.example.other", extra: environment),
      self.class.legacy_plist("/usr/local/bin/ai-optimizer", "run-maintenance", extra: "  <key>Program</key>\n  <string>/usr/local/bin/other-tool</string>\n"),
      self.class.legacy_plist("/usr/local/bin/other-tool", "run-maintenance"),
      self.class.legacy_plist("/usr/local/bin/other-tool", "--with", "/bin/ai-optimizer-maintenance")
    ].each do |plist|
      in_tmpdir do |dir|
        scheduler = scheduler_in(dir, {}, previous: plist)
        assert_raises(AIOptimizer::OwnershipError) { scheduler.unschedule }
        assert_equal plist, File.read(scheduler.plist_path)
      end
    end
  end

  def test_launch_agent_that_cannot_be_removed_is_a_failure
    in_tmpdir do |dir|
      scheduler = scheduler_in(dir, {})
      File.chmod(0o500, scheduler.launch_agents_dir)
      assert_raises(AIOptimizer::InternalError) { scheduler.unschedule }
      assert File.exist?(scheduler.plist_path)
    ensure
      File.chmod(0o700, scheduler.launch_agents_dir)
    end
  end

  def test_hard_linked_launcher_is_refused_without_changing_the_other_file
    in_tmpdir do |dir|
      scheduler = stateful_scheduler(dir)
      scheduler.schedule
      launcher = Dir[File.join(dir, "data", "bin", "*")].first
      other = File.join(dir, "other")
      File.link(launcher, other)
      File.chmod(0o644, other)
      assert_raises(AIOptimizer::OwnershipError) { scheduler.schedule }
      assert_equal 0o644, File.stat(other).mode & 0o777
    end
  end

  def test_named_pipes_are_neither_opened_nor_removed
    in_tmpdir do |dir|
      scheduler = scheduler_in(dir, { PRINT => { status: 113, stdout: "", stderr: "" } }, previous: nil)
      FileUtils.mkdir_p(File.join(dir, "data", "logs"))
      File.mkfifo(File.join(dir, "data", "logs", "daily.out.log"))
      Timeout.timeout(5) { assert_raises(AIOptimizer::OwnershipError) { scheduler.schedule } }

      File.mkfifo(scheduler.plist_path)
      assert_raises(AIOptimizer::OwnershipError) { scheduler.unschedule }
      assert File.exist?(scheduler.plist_path)
    end
  end

  def test_two_paths_that_look_the_same_once_redacted_are_not_the_same_job
    in_tmpdir do |dir|
      redacted = AIOptimizer::Redactor.scrub(File.join(dir, "token=mine", "LaunchAgents", "#{LABEL}.plist"), home: Dir.home)
      assert_includes redacted, "redacted]"
      FileUtils.mkdir_p(File.join(dir, "token=mine"))
      scheduler = scheduler_in(File.join(dir, "token=mine"), PRINT => { status: 0, stdout: "\tpath = #{redacted}\n", stderr: "" })
      assert_raises(AIOptimizer::OwnershipError) { scheduler.unschedule }
    end
  end

  def test_complete_launch_agent_of_an_earlier_release_is_recognized
    rest = <<~PLIST # 0.1.5, which had the most keys
      <key>StartCalendarInterval</key>
      <dict>
        <key>Hour</key>
        <integer>21</integer>
        <key>Minute</key>
        <integer>0</integer>
      </dict>
      <key>ProcessType</key>
      <string>Background</string>
      <key>EnvironmentVariables</key>
      <dict>
        <key>PATH</key>
        <string>/usr/bin:/bin</string>
        <key>AI_OPTIMIZER_DATA_DIR</key>
        <string>/Users/someone/data</string>
        <key>AI_OPTIMIZER_EXECUTABLE</key>
        <string>/usr/local/bin/ai-optimizer</string>
      </dict>
      <key>StandardOutPath</key>
      <string>/Users/someone/data/logs/daily.out.log</string>
      <key>StandardErrorPath</key>
      <string>/Users/someone/data/logs/daily.err.log</string>
    PLIST
    plist = self.class.legacy_plist("/Users/someone/data/bin/ai-optimizer-maintenance", extra: rest)
    assert_match AIOptimizer::Scheduler::OWNED_PLIST, plist
  end

  def test_launch_agent_with_another_products_launcher_is_never_removed
    in_tmpdir do |dir|
      launcher = File.join(dir, "ai-optimizer-maintenance")
      File.write(launcher, "#!/bin/sh\necho other\n")
      scheduler = scheduler_in(dir, {}, previous: self.class.legacy_plist(launcher))
      assert_raises(AIOptimizer::OwnershipError) { scheduler.unschedule }
      File.write(launcher, "#!/bin/sh\nexec '/usr/local/bin/ai-optimizer' run-maintenance\n")
      scheduler_in(dir, { PRINT => { status: 113, stdout: "", stderr: "" } }, previous: self.class.legacy_plist(launcher)).unschedule
      refute File.exist?(scheduler.plist_path)
    end
  end

  def test_job_in_a_folder_whose_name_is_redacted_has_a_way_out
    in_tmpdir do |dir|
      scheduler = scheduler_in(dir, PRINT => { status: 0, stdout: "\tpath = /x/token=[redacted]/#{LABEL}.plist\n", stderr: "" })
      error = assert_raises(AIOptimizer::OwnershipError) { scheduler.unschedule }
      assert_includes error.message, "launchctl bootout gui/501/#{LABEL}"
    end
  end
end
