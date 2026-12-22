# frozen_string_literal: true

require_relative "test_helper"

class CleanupPlannerTest < Minitest::Test
  NOW = Time.utc(2026, 8, 23, 12, 0, 0)

  def source(id:, components:, classification:, eligible:)
    AIOptimizer::StorageSource.new(
      id: id, provider: "test", base: :home, components: components,
      classification: classification, cleanup_eligible: eligible
    )
  end

  def planner(home, sources)
    AIOptimizer::CleanupPlanner.new(
      sources: sources,
      home: home,
      data_dir: File.join(home, "product-data"),
      clock: -> { NOW }
    )
  end

  def write_old_file(path, bytes: 1024 * 1024)
    FileUtils.mkdir_p(File.dirname(path))
    File.open(path, "wb") { |file| file.write("x" * bytes) }
    timestamp = NOW - (45 * 86_400)
    File.utime(timestamp, timestamp, path)
  end

  def test_selects_only_allowlisted_sources_and_never_history
    in_tmpdir do |home|
      cache_source = source(
        id: "test.cache", components: ["cache"],
        classification: "regenerable", eligible: true
      )
      history_source = source(
        id: "test.sessions", components: ["sessions"],
        classification: "historical", eligible: false
      )
      write_old_file(File.join(home, "cache", "cache-private-name"))
      write_old_file(File.join(home, "sessions", "session-private-name"))

      plan = planner(home, [cache_source, history_source]).preview(
        older_than_days: 30,
        min_size_mb: 1
      )
      payload = plan.to_h

      assert_equal ["test.cache"], payload.fetch("sources").map { |item| item.fetch("id") }
      assert payload.fetch("sources").all? { |item| item.fetch("cleanup_eligible") }
      assert_equal 1, payload.fetch("summary").fetch("candidate_files")
      assert_match(/\A[0-9a-f]{64}\z/, payload.fetch("token"))
      serialized = JSON.generate(payload)
      refute_includes serialized, home
      refute_includes serialized, "private-name"
      assert plan.candidates.all? { |candidate| candidate.source.id == "test.cache" }
    end
  end

  def test_refuses_when_other_profiles_could_not_be_looked_for
    in_tmpdir do |home|
      cache = source(id: "test.cache", components: ["cache"], classification: "regenerable", eligible: true)
      write_old_file(File.join(home, "cache", "old"))
      profiles = AIOptimizer::StorageSource.new(
        id: "home.profiles", provider: "test", base: :home, components: ["profiles"],
        classification: "unclassified", cleanup_eligible: false, unavailable: true
      )
      assert_raises(AIOptimizer::OwnershipError) { planner(home, [cache, profiles]).preview(older_than_days: 30, min_size_mb: 1) }
    end
  end

  def test_defaults_and_source_level_minimum_are_enforced
    in_tmpdir do |home|
      cache_source = source(
        id: "test.cache", components: ["cache"],
        classification: "regenerable", eligible: true
      )
      write_old_file(File.join(home, "cache", "small"), bytes: 4_096)

      plan = planner(home, [cache_source]).preview

      assert_equal 30, plan.older_than_days
      assert_equal 100, plan.min_size_mb
      assert_empty plan.candidates
      assert_empty plan.to_h.fetch("sources")
    end
  end

  def test_token_is_deterministic_and_changes_after_metadata_drift
    in_tmpdir do |home|
      cache_source = source(
        id: "test.cache", components: ["cache"],
        classification: "regenerable", eligible: true
      )
      path = File.join(home, "cache", "candidate")
      write_old_file(path)
      cleanup_planner = planner(home, [cache_source])

      first = cleanup_planner.preview(older_than_days: 30, min_size_mb: 1)
      second = cleanup_planner.preview(older_than_days: 30, min_size_mb: 1)
      assert_equal first.token, second.token

      File.open(path, "ab") { |file| file.write("changed") }
      File.utime(NOW - (45 * 86_400), NOW - (45 * 86_400), path)
      changed = cleanup_planner.preview(older_than_days: 30, min_size_mb: 1)
      refute_equal first.token, changed.token
    end
  end

  def test_skips_hard_linked_files_instead_of_overstating_reclaimed_bytes
    in_tmpdir do |home|
      cache_source = source(
        id: "test.cache", components: ["cache"],
        classification: "regenerable", eligible: true
      )
      first = File.join(home, "cache", "first")
      second = File.join(home, "cache", "second")
      write_old_file(first)
      File.link(first, second)

      plan = planner(home, [cache_source]).preview(
        older_than_days: 30,
        min_size_mb: 1
      )

      assert_empty plan.candidates
      assert_equal 0, plan.to_h.fetch("summary").fetch("allocated_bytes")
      assert File.exist?(first)
      assert File.exist?(second)
    end
  end

  def test_refuses_symlinks_and_invalid_filters
    in_tmpdir do |home|
      cache_source = source(
        id: "test.cache", components: ["cache"],
        classification: "regenerable", eligible: true
      )
      outside = File.join(home, "outside")
      FileUtils.mkdir_p(File.join(home, "cache"))
      File.write(outside, "outside")
      File.symlink(outside, File.join(home, "cache", "linked"))
      cleanup_planner = planner(home, [cache_source])

      assert_raises(AIOptimizer::OwnershipError) do
        cleanup_planner.preview(older_than_days: 30, min_size_mb: 1)
      end
      assert_raises(AIOptimizer::UsageError) { cleanup_planner.preview(older_than_days: 0) }
      assert_raises(AIOptimizer::UsageError) { cleanup_planner.preview(older_than_days: 3651) }
      assert_raises(AIOptimizer::UsageError) { cleanup_planner.preview(min_size_mb: 0) }
    end
  end

  def test_refuses_a_symlinked_source_ancestor
    in_tmpdir do |home|
      outside = File.join(home, "outside")
      FileUtils.mkdir_p(File.join(outside, "cache"))
      write_old_file(File.join(outside, "cache", "candidate"))
      File.symlink(outside, File.join(home, ".codex"))
      cache_source = source(
        id: "test.cache", components: [".codex", "cache"],
        classification: "regenerable", eligible: true
      )

      assert_raises(AIOptimizer::OwnershipError) do
        planner(home, [cache_source]).preview(older_than_days: 30, min_size_mb: 1)
      end
    end
  end

  def test_unlistable_directory_refuses_the_preview
    in_tmpdir do |home|
      cache = source(id: "test.cache", components: ["cache"], classification: "regenerable", eligible: true)
      locked = File.join(home, "cache", "locked")
      FileUtils.mkdir_p(locked)
      File.chmod(0, locked)
      assert_raises(AIOptimizer::OwnershipError) { planner(home, [cache]).preview(older_than_days: 30, min_size_mb: 1) }
    ensure
      File.chmod(0o700, locked)
    end
  end

  def test_file_deleted_during_the_preview_is_skipped
    in_tmpdir do |home|
      cache = source(id: "test.cache", components: ["cache"], classification: "regenerable", eligible: true)
      vanished = File.join(home, "cache", "vanished")
      write_old_file(File.join(home, "cache", "stays"))
      write_old_file(vanished)
      original = File.method(:lstat)
      reader = lambda do |path|
        File.delete(vanished) if path == vanished && File.exist?(vanished)
        original.call(path)
      end

      plan = File.stub(:lstat, reader) { planner(home, [cache]).preview(older_than_days: 30, min_size_mb: 1) }
      assert_equal ["stays"], plan.candidates.map(&:relative_path)
    end
  end

  def test_protected_data_reached_through_another_path_is_refused
    in_tmpdir do |home|
      cache = source(id: "test.cache", components: %w[provider cache], classification: "regenerable", eligible: true)
      protected_source = source(id: "test.worktrees", components: %w[provider worktrees], classification: "active", eligible: false)
      write_old_file(File.join(home, "provider", "cache", "branch", "work"))
      cleanup_planner = planner(home, [cache, protected_source])
      assert_equal 1, cleanup_planner.preview(older_than_days: 30, min_size_mb: 1).candidates.length

      # Protected data stored in the cache, then the cache's own folder stored in protected data.
      [File.join(home, "provider", "cache", "branch"), File.join(home, "provider")].each do |target|
        File.symlink(target, File.join(home, "provider", "worktrees"))
        error = assert_raises(AIOptimizer::OwnershipError) { cleanup_planner.preview(older_than_days: 30, min_size_mb: 1) }
        assert_includes error.message, "test.cache"
        File.delete(File.join(home, "provider", "worktrees"))
      end
    end
  end

  # macOS itself links /tmp to /private/tmp, so that link is not refused as a user's link is.
  def test_data_directory_that_is_a_protected_folder_by_another_path_is_refused
    Dir.mktmpdir("ai-optimizer-test-", "/private/tmp") do |home|
      write_old_file(File.join(home, ".codex", "worktrees", "branch", "logs", "daily.out.log"))
      data_dir = File.join(home.delete_prefix("/private"), ".codex", "worktrees", "branch")
      catalog = AIOptimizer::StorageCatalog.new(home: home, data_dir: data_dir)
      cleanup_planner = AIOptimizer::CleanupPlanner.new(sources: catalog.sources, home: home, data_dir: data_dir, clock: -> { NOW })
      error = assert_raises(AIOptimizer::OwnershipError) { cleanup_planner.preview(older_than_days: 30, min_size_mb: 1) }
      assert_includes error.message, "shares a folder with protected data"
    end
  end

  def test_only_the_logs_this_product_writes_are_cleaned_from_its_data_folder
    in_tmpdir do |home|
      data_dir = File.join(home, ".claude-work", "optimizer")
      %w[daily.out.log session.jsonl nested/daily.err.log].each { |name| write_old_file(File.join(data_dir, "logs", name)) }
      catalog = AIOptimizer::StorageCatalog.new(home: home, data_dir: data_dir)
      plan = AIOptimizer::CleanupPlanner.new(sources: catalog.sources, home: home, data_dir: data_dir, clock: -> { NOW })
                                        .preview(older_than_days: 30, min_size_mb: 1)
      assert_equal ["daily.out.log"], plan.candidates.map(&:relative_path)
    end
  end

  def test_protected_folder_in_another_letter_case_is_refused
    in_tmpdir do |home|
      data_dir = File.join(home, ".codex", "Worktrees", "state")
      write_old_file(File.join(data_dir, "logs", "daily.out.log"))
      skip "case-sensitive volume" unless File.exist?(data_dir.downcase.sub(home.downcase, home))
      catalog = AIOptimizer::StorageCatalog.new(home: home, data_dir: data_dir)
      cleanup_planner = AIOptimizer::CleanupPlanner.new(sources: catalog.sources, home: home, data_dir: data_dir, clock: -> { NOW })
      assert_raises(AIOptimizer::OwnershipError) { cleanup_planner.preview(older_than_days: 30, min_size_mb: 1) }
    end
  end

  def test_one_worktree_linked_into_the_cache_is_refused
    in_tmpdir do |home|
      work = File.join(home, ".codex", "cache", "branch")
      write_old_file(File.join(work, "work"))
      catalog = AIOptimizer::StorageCatalog.new(home: home, data_dir: File.join(home, "data"))
      preview = -> { planner(home, catalog.sources).preview(older_than_days: 30, min_size_mb: 1) }
      assert_equal 1, preview.call.candidates.length

      FileUtils.mkdir_p(File.join(home, ".codex", "worktrees", "group"))
      link = File.join(home, ".codex", "worktrees", "group", "branch")
      [work, File.join(home, ".codex", "cache")].each do |target|
        File.symlink(target, link)
        assert_raises(AIOptimizer::OwnershipError) { preview.call }
        File.delete(link)
      end
      # A link that leads nowhere holds no data.
      File.symlink("loop", File.join(home, ".codex", "worktrees", "group", "loop"))
      assert_equal 1, preview.call.candidates.length
    end
  end

  def test_another_profile_that_keeps_its_sessions_in_the_cache_is_refused
    in_tmpdir do |home|
      cache = File.join(home, ".codex", "cache")
      write_old_file(File.join(cache, "session"))
      profile = File.join(home, ".codex-work")
      FileUtils.mkdir_p(profile)
      File.write(File.join(profile, "config.toml"), "")
      catalog = AIOptimizer::StorageCatalog.new(home: home, data_dir: File.join(home, "data"))
      preview = -> { planner(home, catalog.sources).preview(older_than_days: 30, min_size_mb: 1) }

      File.symlink(cache, File.join(profile, "cache"))
      assert_equal 1, preview.call.candidates.length
      File.symlink(cache, File.join(profile, "sessions"))
      assert_raises(AIOptimizer::OwnershipError) { preview.call }
    end
  end

  def test_a_moved_worktrees_folder_that_links_back_into_the_cache_is_refused
    in_tmpdir do |home|
      write_old_file(File.join(home, ".codex", "cache", "branch", "work"))
      elsewhere = File.join(home, "elsewhere")
      Dir.mkdir(elsewhere)
      File.symlink(File.join(home, ".codex", "cache", "branch"), File.join(elsewhere, "branch"))
      File.symlink(elsewhere, File.join(home, ".codex", "worktrees"))
      catalog = AIOptimizer::StorageCatalog.new(home: home, data_dir: File.join(home, "data"))
      assert_raises(AIOptimizer::OwnershipError) { planner(home, catalog.sources).preview(older_than_days: 30, min_size_mb: 1) }
    end
  end

  def test_a_protected_folder_that_cannot_be_searched_is_named
    in_tmpdir do |home|
      write_old_file(File.join(home, ".codex", "cache", "old"))
      locked = File.join(home, ".codex", "sessions", "locked")
      FileUtils.mkdir_p(locked)
      File.chmod(0, locked)
      catalog = AIOptimizer::StorageCatalog.new(home: home, data_dir: File.join(home, "data"))
      error = assert_raises(AIOptimizer::OwnershipError) { planner(home, catalog.sources).preview(older_than_days: 30, min_size_mb: 1) }
      assert_includes error.message, "codex.sessions"
    ensure
      File.chmod(0o700, locked)
    end
  end
end
