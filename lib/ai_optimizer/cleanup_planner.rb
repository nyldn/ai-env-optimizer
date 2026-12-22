# frozen_string_literal: true

require "digest"
require "json"
require "set"

module AIOptimizer
  StorageCandidate = Struct.new(
    :source, :path, :relative_path, :allocated_bytes, :identity_row,
    keyword_init: true
  )

  class CleanupPlan
    attr_reader :candidates, :token, :older_than_days, :min_size_mb

    def initialize(candidates:, token:, older_than_days:, min_size_mb:)
      @candidates = candidates.freeze
      @token = token.freeze
      @older_than_days = older_than_days
      @min_size_mb = min_size_mb
      freeze
    end

    def to_h
      grouped = candidates.group_by { |candidate| candidate.source.id }
      sources = grouped.keys.sort.map do |id|
        matches = grouped.fetch(id)
        {
          "id" => id,
          "cleanup_eligible" => true,
          "candidate_files" => matches.length,
          "allocated_bytes" => matches.sum(&:allocated_bytes)
        }
      end
      {
        "schema_version" => 1,
        "product" => "ai-env-optimizer",
        "compatibility" => { "legacy_names" => ["ai-optimizer"] },
        "mode" => "dry_run",
        "older_than_days" => older_than_days,
        "min_size_mb" => min_size_mb,
        "summary" => {
          "candidate_files" => candidates.length,
          "allocated_bytes" => candidates.sum(&:allocated_bytes)
        },
        "sources" => sources,
        "token" => token
      }
    end
  end

  class CleanupPlanner
    DEFAULT_OLDER_THAN_DAYS = 30
    DEFAULT_MIN_SIZE_MB = 100

    attr_reader :sources, :home, :data_dir

    def initialize(sources:, home:, data_dir:, clock: -> { Time.now })
      @sources = Array(sources).freeze
      @home = File.expand_path(home)
      @data_dir = File.expand_path(data_dir)
      @clock = clock
    end

    def preview(older_than_days: DEFAULT_OLDER_THAN_DAYS,
                min_size_mb: DEFAULT_MIN_SIZE_MB)
      days = validated_integer(older_than_days, 1..3650, "older-than days")
      megabytes = validated_integer(min_size_mb, 1..Float::INFINITY, "minimum size")
      cutoff = @clock.call - (days * 86_400)
      candidates = sources.select(&:cleanup_eligible?).flat_map do |source|
        source_candidates(source, cutoff, megabytes * 1024 * 1024)
      end.sort_by { |candidate| [candidate.source.id, candidate.relative_path] }
      token_rows = [["options", days, megabytes]] + candidates.map(&:identity_row)
      token = Digest::SHA256.hexdigest(JSON.generate(token_rows))
      CleanupPlan.new(
        candidates: candidates,
        token: token,
        older_than_days: days,
        min_size_mb: megabytes
      )
    end

    # Where links in protected folders lead: the identity of each target and of every folder above it.
    def protected_links
      @protected_links ||= begin
        if sources.any?(&:unavailable?)
          raise OwnershipError, "the home folder could not be listed, so protected profiles may have been missed"
        end

        paths = sources.reject(&:unclassified?).map { |other| other.resolve(home: home, data_dir: data_dir) }
        classified = StorageWalk.identities(paths)
        sources.reject(&:cleanup_eligible?).flat_map do |other|
          links = []
          root = other.resolve(home: home, data_dir: data_dir)
          # shortcut: links found inside are not followed further; upgrade if data is kept behind two of them.
          root = File.realpath(root) if StorageWalk.present?(root) && File.exist?(root)
          StorageWalk.each(root, skip: other.unclassified? ? classified : {}) do |entry, stat|
            next unless stat.symlink?

            name = File.basename(entry) if other.unclassified? && File.dirname(entry) == root
            links << [lineage(entry), name]
          end
          links
        rescue SystemCallError
          raise OwnershipError, "protected location #{other.id} could not be searched for links into a cache"
        end
      end
    end

    private

    def validated_integer(value, range, label)
      parsed = Integer(value)
      raise UsageError, "#{label} is out of range" unless range.cover?(parsed)

      parsed
    rescue ArgumentError, TypeError
      raise UsageError, "#{label} must be an integer"
    end

    def source_candidates(source, cutoff, minimum_bytes)
      if source.symlinked_component?(home: home, data_dir: data_dir)
        raise OwnershipError, "cleanup source #{source.id} is behind a symlink"
      end

      root = source.resolve(home: home, data_dir: data_dir)
      return [] unless StorageWalk.present?(root)

      refuse_protected_overlap(source, root)
      matches = []
      seen = Set.new
      StorageWalk.each(root) do |entry, stat|
        raise OwnershipError, "cleanup source #{source.id} contains a symlink" if stat.symlink?
        relative = entry == root ? File.basename(entry) : entry[(root.length + 1)..-1]
        # The data folder can be anywhere, so only the log names this product writes are its own.
        next if source.base == :data_dir && !Scheduler::LOG_FILES.include?(relative)
        next unless stat.file? && stat.mtime < cutoff
        next unless stat.nlink == 1

        identity = [stat.dev, stat.ino]
        next if seen.include?(identity)

        seen << identity
        allocated = allocated_bytes(stat)
        matches << StorageCandidate.new(
          source: source,
          path: entry,
          relative_path: relative,
          allocated_bytes: allocated,
          identity_row: [
            source.id, relative, stat.dev, stat.ino, stat.mode, stat.size,
            stat.respond_to?(:blocks) ? stat.blocks : nil, stat.nlink,
            (stat.mtime.to_f * 1_000_000).to_i
          ]
        ).freeze
      end
      return [] if matches.empty? || matches.sum(&:allocated_bytes) < minimum_bytes

      refuse_linked_protected_data(source, root)
      matches
    rescue SystemCallError
      raise OwnershipError, "cleanup source #{source.id} could not be inspected safely"
    end

    # Two different paths can lead to one folder through links in the home or data path.
    def refuse_protected_overlap(source, root)
      own = lineage(root)
      sources.reject { |other| other.cleanup_eligible? || other.unavailable? }.each do |other|
        theirs = lineage(other.resolve(home: home, data_dir: data_dir))
        # An unclassified source is a whole provider folder, so it normally contains the cache.
        next unless theirs.include?(own.first) || (!other.unclassified? && own.include?(theirs.first))

        raise OwnershipError, "cleanup source #{source.id} shares a folder with protected data"
      end
    end

    # A worktree or session can be stored in the cache and only linked from its usual folder.
    def refuse_linked_protected_data(source, root)
      own = lineage(root).first
      cache_name = File.basename(root, ".noindex")
      protected_links.each do |targets, unclassified_name|
        depth = targets.index(own)
        # A provider folder's own cache link, such as Cache to Cache.noindex, is normal.
        next if depth.nil? || (depth.zero? && unclassified_name == cache_name)

        raise OwnershipError, "cleanup source #{source.id} holds data that a protected folder links to"
      end
    end

    # The identity of a location and of every folder above it, or nothing if it leads nowhere.
    def lineage(path)
      current = File.realpath(path)
      identities = []
      loop do
        stat = File.stat(current)
        identities << [stat.dev, stat.ino]
        return identities if current == File::SEPARATOR

        current = File.dirname(current)
      end
    rescue Errno::ENOENT, Errno::ENOTDIR, Errno::ELOOP
      []
    end

    def allocated_bytes(stat)
      blocks = stat.respond_to?(:blocks) ? stat.blocks : nil
      blocks ? blocks * 512 : stat.size
    end
  end
end
