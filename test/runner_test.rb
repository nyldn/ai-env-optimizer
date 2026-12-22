# frozen_string_literal: true

require_relative "test_helper"

class RunnerTest < Minitest::Test
  def test_a_script_never_finds_its_interpreter_in_the_current_folder
    in_tmpdir do |dir|
      tool = File.join(dir, "tool")
      File.write(tool, "#!/usr/bin/env local-runtime\n")
      File.write(File.join(dir, "local-runtime"), "#!/bin/sh\necho ran\n")
      File.chmod(0o755, tool, File.join(dir, "local-runtime"))
      Dir.chdir(dir) do
        assert_includes AIOptimizer::CommandRunner.new(path: "/usr/bin:/bin:#{dir}").run([tool]).stdout, "ran"
        assert_includes AIOptimizer::CommandRunner.new(home: dir, path: "/usr/bin:/bin:~/").run([tool]).stdout, "ran"
        [".:/usr/bin:/bin", "/usr/bin::/bin", "", "."].each do |path|
          refute AIOptimizer::CommandRunner.new(path: path).run([tool]).success?, path
        end
      end
    end
  end

  def test_records_only_executable_basename
    result = AIOptimizer::CommandRunner.new.run(["/usr/bin/printf", "%s", "secret-argument"])

    assert_equal "printf", result.command
    refute_includes result.to_h.values.join(" "), "%s"
    refute_includes result.to_h.values.join(" "), "secret-argument"
  end

  def test_redacts_home_paths_from_captured_output
    in_tmpdir do |home|
      result = AIOptimizer::CommandRunner.new(home: home).run(
        ["/usr/bin/printf", "%s", File.join(home, "private", "file")]
      )

      refute_includes result.stdout, home
      assert_equal "~/private/file", result.stdout
    end
  end

  def test_times_out_hung_process
    result = AIOptimizer::CommandRunner.new.run(["/bin/sleep", "2"], timeout: 0.05)

    assert result.timed_out
    refute_equal 0, result.status
  end

  def test_descendant_holding_the_pipe_does_not_block
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = AIOptimizer::CommandRunner.new.run(["/bin/sh", "-c", "echo ready; sleep 5 & exit 0"], timeout: 3)

    assert result.success?
    assert_equal "ready\n", result.stdout
    assert result.incomplete
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 4
  end

  def test_captured_output_is_limited_before_redaction
    captured = nil
    scrub = lambda do |text, **_options|
      captured ||= text.bytesize
      text
    end
    AIOptimizer::Redactor.stub(:scrub, scrub) do
      result = AIOptimizer::CommandRunner.new.run(["/bin/dd", "if=/dev/zero", "bs=1048576", "count=3"], timeout: 10)
      assert result.success?
    end
    assert_equal AIOptimizer::CommandRunner::MAX_CAPTURE_BYTES, captured
  end

  def test_only_whole_home_path_components_are_shortened
    assert_equal "~/x /Users/alice/x ~", AIOptimizer::Redactor.scrub("/Users/al/x /Users/alice/x /Users/al", home: "/Users/al")
  end

  def test_output_longer_than_a_report_detail_is_complete
    result = AIOptimizer::CommandRunner.new.run(["/usr/bin/ruby", "-e", "puts 'x' * 5000, 'last'"])
    assert_equal "last", result.stdout.lines.last.chomp
    refute result.incomplete
  end

  def test_output_beyond_the_limit_is_reported_as_incomplete
    limit = AIOptimizer::CommandRunner::MAX_CAPTURE_BYTES
    [[limit, false], [limit + 1, true]].each do |bytes, incomplete|
      result = AIOptimizer::CommandRunner.new.run(["/usr/bin/head", "-c", bytes.to_s, "/dev/zero"])
      assert_equal incomplete, result.incomplete
    end
  end
end
