# frozen_string_literal: true

require_relative "test_helper"
require "socket"

class DiskCleanupTest < Minitest::Test
  HEADER = "# Mole Cleanup Preview - 2026-12-22 12:01:31\n#\n\n"

  # Answers as Mole does: its version, and for a preview the list file.
  class FakeMole
    attr_reader :calls

    def initialize(home, list, version: "1.77.0", status: 0, version_status: 0)
      @home = home
      @list = list
      @version = version
      @status = status
      @version_status = version_status
      @calls = []
    end

    def run(argv, timeout: 10, env: {})
      @calls << argv
      return result(@version_status, "\nMole version #{@version}\nmacOS: 15.6\n") if argv.last == "--version"

      write(@list) if @list
      result(@status, "")
    end

    def write(text)
      path = File.join(@home, *AIOptimizer::DiskCleanup::MOLE_LIST)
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
      assert_equal [1, 0], result.values_at("moved_items", "skipped_items")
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
               File.join(home, "data"), File.join(home, "Library", "Caches", "link"), "#{home}/Library/../.claude/projects",
               folder(home, ".gemini", "tmp"), File.join(home, ".claude.json"), File.join(folder(home, "Library", "LaunchAgents"), "file"),
               File.join(home, ".CLAUDE", "projects"), File.join(home, "missing"),
               "#{home}/../#{File.basename(home)}/elsewhere", File.dirname(folder(home, "Library", "Application Support", "Claude"))]
      File.write(File.join(home, ".claude.json"), "{}")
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
      cleanup(home, FakeMole.new(home, list([cache, folder(home, "Documents")]))).preview
      assert_includes assert_raises(AIOptimizer::InternalError) { cleanup(home, mole).apply(token) }.message, "expired"
      assert File.exist?(cache)
    end
  end

  def test_only_what_the_preview_showed_can_move
    with_home do |home|
      kept, gone, replaced = %w[kept gone replaced].map { |name| folder(home, "Library", "Caches", name) }
      late = File.join(home, "Library", "Caches", "late")
      disk = cleanup(home, FakeMole.new(home, list([kept, gone, replaced, late, kept])))
      preview = disk.preview
      assert_equal [3, 4_500_000, 2], preview.values_at("items", "reclaimable_bytes", "left_out")
      approved = File.join(home, "data", AIOptimizer::DiskCleanup::APPROVAL_LIST)
      assert_equal 0o600, File.stat(approved).mode & 0o777
      assert_equal [gone, kept, replaced], JSON.parse(File.read(approved)).drop(1).map { |row| row.fetch("path") }.sort

      folder(home, "Library", "Caches", "late")
      File.rename(gone, File.join(home, "elsewhere"))
      File.rename(replaced, File.join(home, "original"))
      folder(home, "Library", "Caches", "replaced")
      assert_equal [1, 2], disk.apply(preview.fetch("token")).values_at("moved_items", "skipped_items")
      assert_equal %w[late replaced], Dir.children(File.join(home, "Library", "Caches")).sort
      refute File.exist?(approved)
    end
  end

  def test_an_item_that_changes_during_the_move_is_left_alone
    with_home do |home|
      first, second = %w[a bb].map { |name| folder(home, "Library", "Caches", name) }
      disk = cleanup(home, FakeMole.new(home, list([first, second])))
      token = disk.preview.fetch("token")
      rename = File.method(:rename)
      swap = lambda do |from, to|
        rename.call(from, to)
        next unless from == first

        rename.call(second, "#{second}-old")
        folder(home, "Library", "Caches", "bb")
      end
      result = File.stub(:rename, swap) { disk.apply(token) }
      assert_equal [1, 1], result.values_at("moved_items", "skipped_items")
      assert File.exist?(second)
    end
  end

  def test_links_inside_home_and_data_linked_from_protected_folders_are_left_alone
    with_home do |home|
      folder(home, "real", "cache")
      File.symlink(File.join(home, "real"), File.join(home, "Library", "Caches", "alias"))
      holder = File.dirname(folder(home, "Library", "Caches", "holder", "worktree"))
      FileUtils.mkdir_p(File.join(home, ".codex", "worktrees", "deep"))
      File.symlink(File.join(holder, "worktree"), File.join(home, ".codex", "worktrees", "deep", "linked"))
      paths = [File.join(home, "Library", "Caches", "alias", "cache"), holder, File.join(holder, "worktree"), File.join(holder, "worktree", "file")]
      assert_equal 0, cleanup(home, FakeMole.new(home, list(paths))).preview.fetch("items")
    end
  end

  def test_a_later_preview_of_the_same_items_does_not_renew_a_token
    with_home do |home|
      mole = FakeMole.new(home, list([folder(home, "Library", "Caches", "example")]))
      token = cleanup(home, mole, clock: -> { Time.at(1_800_000_000) }).preview.fetch("token")
      later = cleanup(home, mole, clock: -> { Time.at(1_800_000_000) })
      renewed = later.preview.fetch("token")
      assert_includes assert_raises(AIOptimizer::InternalError) { later.apply(token) }.message, "expired"
      assert_equal 1, later.apply(renewed).fetch("moved_items")
    end
  end

  def test_two_runs_at_once_are_refused
    with_home do |home|
      cache = folder(home, "Library", "Caches", "example")
      mole = FakeMole.new(home, list([cache]))
      second = nil
      mole.define_singleton_method(:write) do |text|
        super(text)
        second ||= begin
          AIOptimizer::DiskCleanup.new(home: home, data_dir: File.join(home, "other-data"), runner: self, executable: "/opt/mole").preview
        rescue AIOptimizer::InternalError => error
          error.message
        end
      end
      token = cleanup(home, mole).preview.fetch("token")
      assert_includes second, "is running"
      File.open(home) do |evening|
        evening.flock(File::LOCK_EX)
        assert_includes assert_raises(AIOptimizer::InternalError) { cleanup(home, mole).apply(token) }.message, "is running"
      end
      assert_equal 1, cleanup(home, mole).apply(token).fetch("moved_items")
    end
  end

  def test_the_saved_list_is_private_and_the_result_is_reported_when_it_cannot_be_removed
    with_home do |home|
      data = File.join(home, "data")
      Dir.mkdir(data)
      assert system("/bin/chmod", "+a", "everyone allow read,file_inherit", data)
      assert system("/bin/chmod", "+a", "everyone allow list,search,directory_inherit", File.join(home, ".Trash"))
      disk = cleanup(home, FakeMole.new(home, list([folder(home, "Library", "Caches", "example")])))
      token = disk.preview.fetch("token")
      listing, = Open3.capture2("/bin/ls", "-le", File.join(data, AIOptimizer::DiskCleanup::APPROVAL_LIST))
      refute_includes listing, "allow"
      File.chmod(0o500, data)
      result = disk.apply(token)
      assert_equal 1, result.fetch("moved_items")
      listing, = Open3.capture2("/bin/ls", "-lde", File.join(home, ".Trash", result.fetch("trash_folder")))
      refute_includes listing, "allow"
    ensure
      File.chmod(0o700, data)
    end
  end

  def test_unknown_sizes_and_section_names_are_not_passed_off
    with_home do |home|
      one, two = %w[one two].map { |name| folder(home, "Library", "Caches", name) }
      preview = cleanup(home, FakeMole.new(home, "#{one}  # size unknown\n=== private-customer ===\n=== Browsers ===\n#{two}  # 2KB\n")).preview
      assert_equal [2, 2000, 1], preview.values_at("items", "reclaimable_bytes", "unknown_sizes")
      assert_equal %w[Browsers Other], preview.fetch("sections").map { |section| section.fetch("name") }.sort
      refute_includes preview.to_s, "private-customer"
    end
  end

  def test_nothing_is_left_in_the_trash_when_no_item_can_move
    with_home do |home|
      cache = folder(home, "Library", "Caches", "example")
      disk = cleanup(home, FakeMole.new(home, list([cache])))
      token = disk.preview.fetch("token")
      error = File.stub(:rename, ->(_from, _to) { raise Errno::EPERM }) { assert_raises(AIOptimizer::InternalError) { disk.apply(token) } }
      assert_includes error.message, "nothing changed"
      assert_empty Dir.children(File.join(home, ".Trash"))
      assert_equal 1, disk.apply(token).fetch("moved_items")
    end
  end

  def test_a_list_that_is_not_understood_stops_everything
    with_home do |home|
      cache = folder(home, "Library", "Caches", "example")
      ["#{home}/Library/Caches/bad\n#{home}/Documents  # 1KB\n", "#{cache}  # huge\n", "surprise\n", "#{cache}\xFF  # 1KB\n"].each do |line|
        assert_raises(AIOptimizer::InternalError) { cleanup(home, FakeMole.new(home, HEADER + line)).preview }
      end
      # Both lines of this one name look like items.
      documents = folder(home, "Documents")
      ["#{cache}  # 1KB\n#{documents}", "#{cache}  # 1KB, more/name\n#{documents}"].each do |hidden|
        FileUtils.mkdir_p(hidden)
        assert_raises(AIOptimizer::InternalError) { cleanup(home, FakeMole.new(home, "#{HEADER}#{hidden}  # 1KB\n")).preview }
        FileUtils.rm_rf(Dir.glob("#{cache}  #*"))
      end
    end
  end

  def test_a_missing_old_or_failing_mole_is_explained
    with_home do |home|
      stale = FakeMole.new(home, nil).tap { |mole| mole.write(list([])) }
      assert_includes assert_raises(AIOptimizer::InternalError) { cleanup(home, FakeMole.new(home, "\n")).preview }.message, "did not write"
      { "did not write" => stale, "1.77.0 or later" => FakeMole.new(home, "", version: "1.52.0"),
        "or later is needed" => FakeMole.new(home, "", version_status: 1), "preview failed" => FakeMole.new(home, "", status: 1) }.each do |text, mole|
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
      assert_equal ["/usr/bin/sandbox-exec"], mole.calls.map(&:first).uniq
    end
  end

  # The real sandbox, around a program that tries to do what a preview must not.
  def test_the_sandbox_stops_a_preview_from_deleting_or_seeing_the_trash
    with_home do |home|
      server = TCPServer.new("127.0.0.1", 0)
      assert system("/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", server.addr[1].to_s, out: File::NULL, err: File::NULL)
      Dir.mkdir(File.join(home, ".config"), 0o700)
      cache = folder(home, "Library", "Caches", "example")
      File.write(File.join(home, ".Trash", "kept"), "x")
      tool = File.join(home, "mole")
      File.write(tool, <<~SCRIPT)
        #!/bin/sh
        rm -rf "$HOME/Library/Caches/example" "$HOME/.Trash/kept"
        [ "$1" = --version ] && { echo "Mole version 1.77.0"; exit; }
        for place in "$HOME/escape" "$(dirname "$HOME")/escape-$$" "/private/var/tmp/escape-$$"; do
          touch "$place" && echo "=== $place" && rm "$place"
        done > "$TMPDIR/escaped"
        /bin/launchctl list >> "$TMPDIR/escaped"
        /usr/bin/osascript -e 'return 1' >> "$TMPDIR/escaped"
        /usr/bin/nc -z -w 2 127.0.0.1 #{server.addr[1]} && echo "network" >> "$TMPDIR/escaped"
        chmod 755 "$HOME/.config" && echo "settings folder" >> "$TMPDIR/escaped"
        mktemp > /dev/null || echo "mktemp failed" >> "$TMPDIR/escaped"
        mkdir -p "$HOME/.config/mole"
        cat << END > "$HOME/.config/mole/escaped"
        $(cat "$TMPDIR/escaped")
        END
        { echo "=== Test ==="; echo "$HOME/Library/Caches/example  # 2KB"; ls "$HOME/.Trash" | sed "s|.*|$HOME/.Trash/&  # 1KB|"; } > "$HOME/.config/mole/clean-list.txt"
      SCRIPT
      File.chmod(0o755, tool)
      disk = AIOptimizer::DiskCleanup.new(home: home, data_dir: File.join(home, "data"), runner: AIOptimizer::CommandRunner.new(home: home), executable: tool)
      assert_equal 1, disk.preview.fetch("items")
      assert File.exist?(File.join(cache, "file"))
      assert File.exist?(File.join(home, ".Trash", "kept"))
      assert_equal "", File.read(File.join(home, ".config", "mole", "escaped")).strip
      refute_includes File.read(File.join(home, *AIOptimizer::DiskCleanup::MOLE_LIST)), ".Trash"
    ensure
      server&.close
    end
  end

  def test_files_behind_links_in_other_protected_folders_are_left_alone
    with_home do |home|
      paths = [%w[.gemini oauth_creds.json], %w[.gemini antigravity-cli deep notes.md], %w[Library LaunchAgents job.plist], %w[.claude.json]].map do |parts|
        real = File.join(home, "Library", "Caches", "real-#{parts.last}")
        File.write(real, "x")
        FileUtils.mkdir_p(File.join(home, *parts[0...-1]))
        File.symlink(real, File.join(home, *parts))
        real
      end
      assert_equal 0, cleanup(home, FakeMole.new(home, list(paths))).preview.fetch("items")
    end
  end

  def test_a_file_that_is_not_a_saved_preview_is_never_replaced
    with_home do |home|
      disk = cleanup(home, FakeMole.new(home, list([folder(home, "Library", "Caches", "example")])))
      disk.preview
      path = File.join(home, "data", AIOptimizer::DiskCleanup::APPROVAL_LIST)
      File.write(path, "mine")
      assert_includes assert_raises(AIOptimizer::OwnershipError) { disk.preview }.message, "move it elsewhere"
      assert_equal "mine", File.read(path)
    end
  end

  def test_a_protected_folder_that_cannot_be_searched_is_explained
    with_home do |home|
      closed = folder(home, ".codex", "sessions", "closed")
      File.chmod(0o000, closed)
      error = assert_raises(AIOptimizer::InternalError) { cleanup(home, FakeMole.new(home, list([folder(home, "Library", "Caches", "example")]))).preview }
      assert_includes error.message, "repair its permissions"
    ensure
      File.chmod(0o700, closed)
    end
  end
end
