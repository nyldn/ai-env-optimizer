# frozen_string_literal: true

require_relative "test_helper"

class StorageSourceTest < Minitest::Test
  def test_resolves_only_below_the_declared_base
    in_tmpdir do |home|
      data_dir = File.join(home, "data")
      source = AIOptimizer::StorageSource.new(
        id: "claude.projects", provider: "claude", base: :home,
        components: [".claude", "projects"], classification: "historical",
        cleanup_eligible: false
      )

      assert_equal File.join(home, ".claude", "projects"),
                   source.resolve(home: home, data_dir: data_dir)
      assert source.frozen?
      assert source.components.frozen?
    end
  end

  def test_refuses_parent_traversal_and_invalid_identifiers
    assert_raises(AIOptimizer::OwnershipError) do
      AIOptimizer::StorageSource.new(
        id: "bad.source", provider: "test", base: :home,
        components: ["..", "outside"], classification: "regenerable",
        cleanup_eligible: true
      )
    end
    assert_raises(ArgumentError) do
      AIOptimizer::StorageSource.new(
        id: "BAD PATH", provider: "test", base: :home,
        components: ["cache"], classification: "regenerable",
        cleanup_eligible: true
      )
    end
  end

  def test_protected_sources_cannot_be_cleanup_eligible
    %w[historical active unclassified].each do |classification|
      assert_raises(ArgumentError) do
        AIOptimizer::StorageSource.new(
          id: "test.#{classification}", provider: "test", base: :home,
          components: [classification], classification: classification,
          cleanup_eligible: true
        )
      end
    end
  end

  def test_catalog_has_unique_non_overlapping_paths_and_protects_history
    in_tmpdir do |home|
      catalog = AIOptimizer::StorageCatalog.new(
        home: home,
        data_dir: File.join(home, "Library", "Application Support", "io.github.nyldn.ai-env-optimizer")
      )
      sources = catalog.sources
      ids = sources.map(&:id)
      resolved = sources.reject(&:unclassified?).map { |source| source.resolve(home: home, data_dir: catalog.data_dir) }

      assert_equal ids.uniq.sort, ids.sort
      assert_equal resolved.uniq.sort, resolved.sort
      resolved.combination(2) do |left, right|
        refute left.start_with?(right + File::SEPARATOR), "#{left} nested below #{right}"
        refute right.start_with?(left + File::SEPARATOR), "#{right} nested below #{left}"
      end
      protected_sources = sources.select do |source|
        %w[historical active unclassified].include?(source.classification)
      end
      refute_empty protected_sources
      assert protected_sources.none?(&:cleanup_eligible?)
      assert sources.any? { |source| source.id == "product.logs" && source.cleanup_eligible? }
    end
  end

  def catalog_for(home)
    AIOptimizer::StorageCatalog.new(home: home, data_dir: File.join(home, "data"))
  end

  def test_app_cache_uses_the_noindex_directory_behind_the_symlink
    in_tmpdir do |home|
      app = File.join(home, "Library", "Application Support", "Claude")
      app_cache = -> { catalog_for(home).sources.find { |source| source.id == "claude.app_cache" } }
      FileUtils.mkdir_p(app)
      assert_equal "Cache", app_cache.call.components.last

      FileUtils.mkdir_p(File.join(app, "Cache.noindex"))
      File.symlink("Cache.noindex", File.join(app, "Cache"))
      assert_equal "Cache.noindex", app_cache.call.components.last
      refute app_cache.call.symlinked_component?(home: home, data_dir: File.join(home, "data"))
    end
  end

  def test_other_profiles_are_found_by_marker_and_protected
    in_tmpdir do |home|
      { ".claude-private" => ".claude.json", ".codex-private" => "config.toml",
        ".codex-signed-in" => "auth.json", ".claude-mem" => ".claude.json", ".claude-unrelated" => "notes.txt" }.each do |name, marker|
        FileUtils.mkdir_p(File.join(home, name))
        File.write(File.join(home, name, marker), "{}")
      end
      File.symlink(File.join(home, ".claude-private"), File.join(home, ".claude-linked"))

      profiles = catalog_for(home).sources.select { |source| source.id.include?("profile") }
      assert_equal %w[claude.profile_1 codex.profile_1 codex.profile_2], profiles.map(&:id).sort
      assert profiles.none?(&:cleanup_eligible?)
    end
  end

  def test_data_directory_inside_a_profile_does_not_break_the_catalog
    in_tmpdir do |home|
      profile = File.join(home, ".claude-work")
      FileUtils.mkdir_p(File.join(profile, "optimizer", "logs"))
      File.write(File.join(profile, ".claude.json"), "{}")
      File.write(File.join(profile, "optimizer", "logs", "run.log"), "x")
      data_dir = File.join(profile, "optimizer")
      sources = AIOptimizer::StorageCatalog.new(home: home, data_dir: data_dir).sources
      measured = AIOptimizer::StorageScanner.new(sources: sources, home: home, data_dir: data_dir).scan
      files = measured.map { |item| [item.fetch("id"), item.fetch("file_count")] }.to_h

      assert_equal 1, files.fetch("product.logs")
      assert_equal 1, files.fetch("claude.profile_1")
    end
  end

  def test_home_that_cannot_be_listed_does_not_break_the_catalog
    in_tmpdir do |home|
      File.chmod(0o311, home)
      assert catalog_for(home).sources.any?
    ensure
      File.chmod(0o700, home)
    end
  end
end
