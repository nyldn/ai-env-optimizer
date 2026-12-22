# frozen_string_literal: true

module AIOptimizer
  class StorageSource
    CLASSIFICATIONS = %w[regenerable bounded_logs historical active unclassified].freeze
    BASES = %i[home application_support data_dir].freeze

    attr_reader :id, :provider, :base, :components, :classification,
                :process_names

    def initialize(id:, provider:, base:, components:, classification:,
                   cleanup_eligible:, process_names: [], unavailable: false)
      raise ArgumentError, "invalid source id" unless id.to_s.match?(/\A[a-z0-9_.]+\z/)
      raise ArgumentError, "invalid provider" unless provider.to_s.match?(/\A[a-z0-9-]+\z/)
      raise ArgumentError, "invalid classification" unless CLASSIFICATIONS.include?(classification)
      raise ArgumentError, "invalid base" unless BASES.include?(base)
      raise ArgumentError, "storage source needs components" if components.empty?
      if components.any? { |item| item.to_s.empty? || %w[. ..].include?(item) || item.to_s.include?(File::SEPARATOR) }
        raise OwnershipError, "unsafe storage component"
      end
      if cleanup_eligible && %w[historical active unclassified].include?(classification)
        raise ArgumentError, "protected storage cannot be cleanup eligible"
      end

      @id = id.to_s.dup.freeze
      @provider = provider.to_s.dup.freeze
      @base = base
      @components = components.map { |item| item.to_s.dup.freeze }.freeze
      @classification = classification.dup.freeze
      @cleanup_eligible = !!cleanup_eligible
      @unavailable = unavailable
      @process_names = process_names.map { |item| item.to_s.dup.freeze }.freeze
      freeze
    end

    def cleanup_eligible?
      @cleanup_eligible
    end

    # The catalog could not look for this source, so its size is unknown.
    def unavailable?
      @unavailable
    end

    # An unclassified source covers whatever other catalog sources under its root do not.
    def unclassified?
      classification == "unclassified"
    end

    def resolve(home:, data_dir:)
      root = base_root(home: home, data_dir: data_dir)
      path = File.expand_path(File.join(root, *components))
      prefix = root.end_with?(File::SEPARATOR) ? root : root + File::SEPARATOR
      raise OwnershipError, "storage source escapes its base" unless path.start_with?(prefix)

      path
    end

    def symlinked_component?(home:, data_dir:)
      prefixes = base_prefixes(home: home, data_dir: data_dir)
      current = prefixes.last
      components.each do |component|
        current = File.join(current, component)
        prefixes << current
      end
      prefixes.any? { |path| File.symlink?(path) }
    end

    private

    def base_root(home:, data_dir:)
      case base
      when :home
        File.expand_path(home)
      when :application_support
        File.join(File.expand_path(home), "Library", "Application Support")
      when :data_dir
        File.expand_path(data_dir)
      end
    end

    def base_prefixes(home:, data_dir:)
      expanded_home = File.expand_path(home)
      root = base_root(home: home, data_dir: data_dir)
      return [expanded_home] if root == expanded_home

      home_prefix = expanded_home.end_with?(File::SEPARATOR) ? expanded_home : expanded_home + File::SEPARATOR
      return external_prefixes(root) unless root.start_with?(home_prefix)

      relative_components = root.delete_prefix(home_prefix).split(File::SEPARATOR)
      relative_components.each_with_object([expanded_home]) do |component, prefixes|
        prefixes << File.join(prefixes.last, component)
      end
    end

    # macOS itself links /tmp and /var; only links a user could have made are refused.
    def external_prefixes(root)
      parents = []
      current = root
      until current == File::SEPARATOR
        parents.unshift(current)
        current = File.dirname(current)
      end
      parents.reject { |path| File.symlink?(path) && File.lstat(path).uid.zero? }
    end
  end
end
