# frozen_string_literal: true

module AIOptimizer
  class StorageCatalog
    DEFINITIONS = [
      ["claude.projects", "claude", :home, [".claude", "projects"], "historical", false, []],
      ["claude.transcripts", "claude", :home, [".claude", "transcripts"], "historical", false, []],
      ["claude.plugin_cache", "claude", :home, [".claude", "plugins", "cache"], "active", false, []],
      ["claude.marketplaces", "claude", :home, [".claude", "plugins", "marketplaces"], "active", false, []],
      ["claude.app_cache", "claude", :application_support, ["Claude", "Cache"], "regenerable", true, ["Claude"]],
      ["claude.code_cache", "claude", :application_support, ["Claude", "Code Cache"], "regenerable", true, ["Claude"]],
      ["claude.gpu_cache", "claude", :application_support, ["Claude", "GPUCache"], "regenerable", true, ["Claude"]],
      ["claude.local_sessions", "claude", :application_support, ["Claude", "local-agent-mode-sessions"], "historical", false, []],
      ["claude.vm_bundles", "claude", :application_support, ["Claude", "vm_bundles"], "active", false, []],
      ["codex.sessions", "codex", :home, [".codex", "sessions"], "historical", false, []],
      ["codex.archived_sessions", "codex", :home, [".codex", "archived_sessions"], "historical", false, []],
      ["codex.thread_history", "codex", :home, [".codex", "thread_history_1.sqlite"], "historical", false, []],
      ["codex.generated_images", "codex", :home, [".codex", "generated_images"], "historical", false, []],
      ["codex.packages", "codex", :home, [".codex", "packages"], "active", false, []],
      ["codex.plugins", "codex", :home, [".codex", "plugins"], "active", false, []],
      ["codex.worktrees", "codex", :home, [".codex", "worktrees"], "active", false, []],
      ["codex.cache", "codex", :home, [".codex", "cache"], "regenerable", true, %w[Codex codex ChatGPT]],
      ["claude_mem.index", "claude-mem", :home, [".claude-mem", "chroma"], "historical", false, []],
      ["claude_mem.database", "claude-mem", :home, [".claude-mem", "claude-mem.db"], "historical", false, []],
      ["claude_mem.logs", "claude-mem", :home, [".claude-mem", "logs"], "bounded_logs", false, []],
      ["product.logs", "ai-env-optimizer", :data_dir, ["logs"], "bounded_logs", true, []],
      ["claude.unclassified", "claude", :home, [".claude"], "unclassified", false, []],
      ["claude.app_unclassified", "claude", :application_support, ["Claude"], "unclassified", false, []],
      ["codex.unclassified", "codex", :home, [".codex"], "unclassified", false, []],
      ["claude_mem.unclassified", "claude-mem", :home, [".claude-mem"], "unclassified", false, []]
    ].freeze
    PROFILE_MARKERS = { "claude" => %w[.claude.json], "codex" => %w[config.toml auth.json] }.freeze

    attr_reader :home, :data_dir, :sources

    def initialize(home:, data_dir:)
      @home = File.expand_path(home)
      @data_dir = File.expand_path(data_dir)
      @sources = (DEFINITIONS + profile_definitions + legacy_app_cache).map do |id, provider, base, components, classification, eligible, processes, unavailable|
        StorageSource.new(
          id: id,
          provider: provider,
          base: base,
          components: id == "claude.app_cache" ? app_cache_components(components) : components,
          classification: classification,
          cleanup_eligible: eligible,
          process_names: processes,
          unavailable: unavailable || false
        )
      end.freeze
      validate_unique_ids
      validate_non_overlapping_paths
    end

    private

    # Newer Claude Desktop builds make Cache a symlink to Cache.noindex.
    def app_cache_components(components)
      noindex = ["Claude", "Cache.noindex"]
      File.directory?(File.join(home, "Library", "Application Support", *noindex)) ? noindex : components
    end

    # Cache is separate data unless it is the usual link to Cache.noindex.
    def legacy_app_cache
      cache = File.join(home, "Library", "Application Support", "Claude", "Cache")
      return [] unless File.directory?("#{cache}.noindex") && StorageWalk.present?(cache)
      return [] if File.symlink?(cache) && real_path(cache) == real_path("#{cache}.noindex")

      [["claude.app_cache_legacy", "claude", :application_support, %w[Claude Cache], "regenerable", true, ["Claude"]]]
    end

    # Extra profiles are numbered because their directory names can be private.
    def profile_definitions
      entries = Dir.children(home).sort
      PROFILE_MARKERS.flat_map do |provider, markers|
        profiles = entries.select do |name|
          name.start_with?(".#{provider}-") && name != ".claude-mem" && profile?(File.join(home, name), markers)
        end
        # A link to a profile already listed adds nothing; any other link is reported as unknown.
        links, directories = profiles.partition { |name| File.symlink?(File.join(home, name)) }
        listed = (directories + [".#{provider}"]).map { |name| real_path(File.join(home, name)) }.compact
        links.reject! { |name| listed.include?(real_path(File.join(home, name))) }
        (directories + links).sort.each_with_index.map do |name, index|
          ["#{provider}.profile_#{index + 1}", provider, :home, [name], "unclassified", false, []]
        end
      end
    rescue SystemCallError
      [["home.profiles", "ai-env-optimizer", :home, ["profiles"], "unclassified", false, [], true]]
    end

    # A directory that cannot be searched is kept, so its size is reported as unknown.
    def profile?(path, markers)
      return false unless File.directory?(path)

      !File.executable?(path) || markers.any? { |marker| File.file?(File.join(path, marker)) }
    end

    def real_path(path)
      File.realpath(path)
    rescue SystemCallError
      nil
    end

    def validate_unique_ids
      ids = sources.map(&:id)
      raise InternalError, "duplicate storage source id" unless ids.uniq.length == ids.length
    end

    def validate_non_overlapping_paths
      paths = sources.reject(&:unclassified?).map { |source| source.resolve(home: home, data_dir: data_dir) }
      # Cleanup also compares the real folders, which covers links and letter case.
      paths.combination(2) do |left, right|
        left_prefix = left.end_with?(File::SEPARATOR) ? left : left + File::SEPARATOR
        right_prefix = right.end_with?(File::SEPARATOR) ? right : right + File::SEPARATOR
        if left == right || left.start_with?(right_prefix) || right.start_with?(left_prefix)
          raise InternalError, "overlapping storage sources"
        end
      end
    end
  end
end
