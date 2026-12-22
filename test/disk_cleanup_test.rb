# frozen_string_literal: true

require_relative "test_helper"

class DiskCleanupTest < Minitest::Test
  HEADER = "# Mole Cleanup Preview - 2026-12-22 12:01:31\n#\n\n"

  # Answers as Mole does: its version, and for a preview the list file.
  class FakeMole
    attr_reader :calls

    def initialize(home, list, version: "1.77.0", status: 0)
      @home = home
      @list = list
      @version = version
      @status = status
      @calls = []
    end

    def run(argv, timeout: 10, env: {})
      @calls << argv
      return result(0, "\nMole version #{@version}\nmacOS: 15.6\n") if argv.last == "--version"

      write(@list) if @list
      result(@status, "")
    end

    def write(text)
      path = File.join(@home, *AIOptimizer::DiskCleanup::LIST)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end

    def result(status, stdout)
      AIOptimizer::CommandResult.new("mole", status, stdout, "", false, 0.1)
    end
  end

  def with_home
    in_tmpdir do |dir|
      home = File.realpath(dir)
      FileUtils.mkdir_p([File.join(home, ".Trash"), File.join(home, "Library", "Caches")])
      yield home
    end
  end

  def folder(home, *parts)
    File.join(home, *parts).tap do |path|
      FileUtils.mkdir_p(path)
      File.write(File.join(path, "file"), "content")
    end
  end

  def list(paths)
    HEADER + "=== User essentials ===\n" + paths.map { |path| "#{path}  # 1.5MB\n" }.join
  end

  def cleanup(home, mole, clock: -> { Time.now })
    AIOptimizer::DiskCleanup.new(home: home, data_dir: File.join(home, "data"), runner: mole, executable: "/opt/mole", clock: clock)
  end

  def test_only_the_approved_items_move_to_the_trash
    with_home do |home|
      cache = folder(home, "Library", "Caches", "example")
      other = folder(home, "Library", "Caches", "not-listed")
      disk = cleanup(home, FakeMole.new(home, list([cache, File.join(cache, "file"), "/Library/Caches/outside"])))
      preview = disk.preview
      assert_equal [1, 1_500_000], preview.values_at("items", "reclaimable_bytes")
      assert_equal [{ "name" => "User essentials", "items" => 1, "bytes" => 1_500_000 }], preview.fetch("sections")
      refute_includes preview.to_s, home
      assert File.exist?(cache)

      result = disk.apply(preview.fetch("token"))
      assert_equal [1, 2], result.values_at("moved_items", "skipped_items")
      assert_equal "content", File.read(File.join(home, ".Trash", result.fetch("trash_folder"), "Library", "Caches", "example", "file"))
      refute File.exist?(cache)
      assert File.exist?(other)
    end
  end

  def test_protected_places_are_never_listed_or_moved
    with_home do |home|
      sessions = folder(home, ".claude", "projects")
      profile = folder(home, ".codex-work")
      File.write(File.join(profile, "auth.json"), "x")
      real = folder(home, "Library", "Caches", "linked-memory")
      File.symlink(real, File.join(home, ".claude-mem"))
      outside = folder(home, "elsewhere")
      File.symlink(outside, File.join(home, "Library", "Caches", "link"))
      paths = [home, File.dirname(sessions), sessions, File.join(sessions, "file"), profile, real, File.join(home, ".Trash"),
               folder(home, "data"), File.join(home, "Library", "Caches", "link"), "#{home}/Library/../.claude/projects",
               File.join(home, ".CLAUDE", "projects"), File.join(home, "missing"),
               "#{home}/../#{File.basename(home)}/elsewhere", File.dirname(folder(home, "Library", "Application Support", "Claude"))]
      disk = cleanup(home, FakeMole.new(home, list(paths)))
      preview = disk.preview
      assert_equal 0, preview.fetch("items")
      assert_raises(AIOptimizer::InternalError) { disk.apply(preview.fetch("token")) }
      assert File.exist?(File.join(sessions, "file"))
      assert_empty Dir.children(File.join(home, ".Trash"))
    end
  end

  def test_an_item_reached_through_a_link_out_of_home_is_left_alone
    with_home do |home|
      in_tmpdir do |other|
        folder(other, "shared")
        File.symlink(File.realpath(other), File.join(home, "Library", "Caches", "link"))
        assert_equal 0, cleanup(home, FakeMole.new(home, list([File.join(home, "Library", "Caches", "link", "shared")]))).preview.fetch("items")
      end
    end
  end

  def test_a_changed_or_old_list_must_be_previewed_again
    with_home do |home|
      cache = folder(home, "Library", "Caches", "example")
      mole = FakeMole.new(home, list([cache]))
      token = cleanup(home, mole).preview.fetch("token")
      late = cleanup(home, mole, clock: -> { Time.now + 3700 })
      assert_includes assert_raises(AIOptimizer::InternalError) { late.apply(token) }.message, "expired"
      mole.write(list([cache, folder(home, "Documents")]))
      assert_includes assert_raises(AIOptimizer::InternalError) { cleanup(home, mole).apply(token) }.message, "expired"
      assert File.exist?(cache)
    end
  end

  def test_a_list_that_is_not_understood_stops_everything
    with_home do |home|
      cache = folder(home, "Library", "Caches", "example")
      ["#{home}/Library/Caches/bad\n#{home}/Documents  # 1KB\n", "#{cache}  # huge\n", "surprise\n", "#{cache}\xFF  # 1KB\n"].each do |line|
        assert_raises(AIOptimizer::InternalError) { cleanup(home, FakeMole.new(home, HEADER + line)).preview }
      end
    end
  end

  def test_a_missing_old_or_failing_mole_is_explained
    with_home do |home|
      stale = FakeMole.new(home, nil).tap { |mole| mole.write(list([])) }
      File.utime(Time.now - 60, Time.now - 60, File.join(home, *AIOptimizer::DiskCleanup::LIST))
      { "did not write" => stale, "1.77.0 or later" => FakeMole.new(home, "", version: "1.52.0"),
        "preview failed" => FakeMole.new(home, "", status: 1) }.each do |text, mole|
        assert_includes assert_raises(AIOptimizer::InternalError) { cleanup(home, mole).preview }.message, text
      end
      missing = AIOptimizer::DiskCleanup.new(home: home, data_dir: home, runner: nil, executable: nil)
      assert_includes assert_raises(AIOptimizer::InternalError) { missing.preview }.message, "brew install mole"
    end
  end

  def test_only_the_preview_of_mole_is_ever_run
    with_home do |home|
      mole = FakeMole.new(home, list([folder(home, "Library", "Caches", "example")]))
      disk = cleanup(home, mole)
      disk.apply(disk.preview.fetch("token"))
      assert_equal [%w[--version], %w[clean --dry-run]], mole.calls.map { |argv| argv.drop(argv.index("/opt/mole") + 1) }
      assert_equal "/usr/bin/sandbox-exec", mole.calls.last.first
    end
  end

  # The real sandbox, around a program that tries to do what a preview must not.
  def test_the_sandbox_stops_a_preview_from_deleting_or_seeing_the_trash
    with_home do |home|
      cache = folder(home, "Library", "Caches", "example")
      File.write(File.join(home, ".Trash", "kept"), "x")
      tool = File.join(home, "mole")
      File.write(tool, <<~SCRIPT)
        #!/bin/sh
        [ "$1" = --version ] && { echo "Mole version 1.77.0"; exit; }
        rm -rf "$HOME/Library/Caches/example" "$HOME/.Trash/kept"
        mkdir -p "$HOME/.config/mole"
        { echo "=== Test ==="; echo "$HOME/Library/Caches/example  # 2KB"; ls "$HOME/.Trash" | sed "s|.*|$HOME/.Trash/&  # 1KB|"; } > "$HOME/.config/mole/clean-list.txt"
      SCRIPT
      File.chmod(0o755, tool)
      disk = AIOptimizer::DiskCleanup.new(home: home, data_dir: File.join(home, "data"), runner: AIOptimizer::CommandRunner.new(home: home), executable: tool)
      assert_equal 1, disk.preview.fetch("items")
      assert File.exist?(File.join(cache, "file"))
      assert File.exist?(File.join(home, ".Trash", "kept"))
      refute_includes File.read(File.join(home, *AIOptimizer::DiskCleanup::LIST)), ".Trash"
    end
  end
end
