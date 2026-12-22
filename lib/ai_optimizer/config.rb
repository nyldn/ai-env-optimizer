# frozen_string_literal: true

require "fileutils"
require "json"

module AIOptimizer
  class Config
    PRODUCT_ID = "ai-env-optimizer"
    LEGACY_PRODUCT_IDS = ["ai-optimizer"].freeze
    APPLICATION_SUPPORT_NAME = "io.github.nyldn.ai-env-optimizer"
    LEGACY_APPLICATION_SUPPORT_NAMES = ["io.github.nyldn.ai-optimizer"].freeze
    DEFAULT_STORAGE_WARNING_BYTES = 10 * 1024 * 1024 * 1024

    attr_reader :data_dir, :path, :manifest_path, :default_workspace_root

    def self.default_data_dir(home = Dir.home)
      support = File.join(home, "Library", "Application Support")
      canonical = File.join(support, APPLICATION_SUPPORT_NAME)
      return canonical if File.exist?(canonical)

      legacy = LEGACY_APPLICATION_SUPPORT_NAMES.map { |name| File.join(support, name) }
                                                .find { |path| File.exist?(path) }
      legacy || canonical
    end

    def initialize(data_dir: nil, default_workspace_root: nil)
      @data_dir = File.expand_path(data_dir || self.class.default_data_dir)
      @path = File.join(@data_dir, "config.json")
      @manifest_path = File.join(@data_dir, "state-manifest.json")
      @default_workspace_root = File.expand_path(default_workspace_root || inferred_workspace_root)
    end

    def defaults
      {
        "schema_version" => 1,
        "workspace_root" => default_workspace_root,
        "schedule" => { "enabled" => false, "hour" => 21, "minute" => 0 },
        "storage" => { "warning_bytes" => DEFAULT_STORAGE_WARNING_BYTES },
        "unattended" => false,
        "weekly_disk_preview" => false,
        "telemetry" => false
      }
    end

    def storage_warning_bytes(values = nil)
      loaded = values || load
      storage = loaded["storage"]
      candidate = storage.is_a?(Hash) ? storage["warning_bytes"] : nil
      candidate.is_a?(Integer) && candidate.positive? ? candidate : DEFAULT_STORAGE_WARNING_BYTES
    rescue ConfigError, OwnershipError
      DEFAULT_STORAGE_WARNING_BYTES
    end

    def load
      verify_existing_ownership
      return defaults unless StorageWalk.present?(path)
      raise OwnershipError, "refusing to read symlinked config" if File.symlink?(path)
      raise ConfigError, "config is not a regular file" unless File.file?(path)

      parsed = JSON.parse(File.binread(path))
      raise ConfigError, "config root must be an object" unless parsed.is_a?(Hash)

      merged = defaults.merge(parsed)
      unless merged["workspace_root"].is_a?(String) && merged["schedule"].is_a?(Hash)
        raise ConfigError, "config values have the wrong type"
      end
      { "hour" => 23, "minute" => 59 }.each do |key, last|
        value = merged["schedule"].fetch(key, 0)
        raise ConfigError, "config schedule time is out of range" unless value.is_a?(Integer) && value.between?(0, last)
      end
      File.expand_path(merged["workspace_root"]) # raises for the home of an unknown user
      merged
    rescue JSON::ParserError
      raise ConfigError, "invalid config JSON"
    rescue ArgumentError
      raise ConfigError, "config workspace root is not a usable path"
    rescue SystemCallError
      raise ConfigError, "config could not be read"
    end

    def verify_existing_ownership
      return unless Dir.exist?(data_dir)
      return if Dir.children(data_dir).empty?
      return if owned?

      raise OwnershipError, "AI Environment Optimizer data directory is not product-owned"
    end

    # Takes ownership of an empty or already owned data directory.
    def claim
      claim_directory
    end

    def save(config)
      raise ConfigError, "config root must be an object" unless config.is_a?(Hash)

      serialized = JSON.pretty_generate(config) + "\n"
      JSON.parse(serialized)
      claim_directory
      atomic_write(path, serialized, 0o600)
      write_manifest
      config
    rescue JSON::GeneratorError, JSON::ParserError
      raise ConfigError, "invalid config"
    end

    def save_json(serialized)
      parsed = JSON.parse(serialized)
      save(parsed)
    rescue JSON::ParserError
      raise ConfigError, "invalid config JSON"
    end

    def atomic_write(target, content, mode)
      assert_contained_target(target)
      TemporaryFile.replace(target, content, mode)
    end

    private

    def inferred_workspace_root
      candidate = File.join(Dir.home, "git")
      Dir.exist?(candidate) ? candidate : Dir.pwd
    end

    def claim_directory
      raise OwnershipError, "data directory must not be a symlink" if File.symlink?(data_dir)

      if File.exist?(data_dir) && !File.directory?(data_dir)
        raise OwnershipError, "AI Environment Optimizer data path is not a directory"
      end
      FileUtils.mkdir_p(data_dir, mode: 0o700)
      if !Dir.children(data_dir).empty? && !owned?
        raise OwnershipError, "refusing to claim a nonempty unowned data directory"
      end
      File.chmod(0o700, data_dir)
      root = File.realpath(data_dir)
      folders = %w[bin logs reports reports/history].map { |name| File.join(root, name) }
      # Not behind a link, which could lead to a folder of somebody else.
      TemporaryFile.remove_access_lists(root, *folders.select { |path| File.directory?(path) && File.realpath(path) == path })
      write_manifest unless owned_manifest?
    end

    def assert_contained_target(target)
      expanded = File.expand_path(target)
      prefix = data_dir.end_with?(File::SEPARATOR) ? data_dir : data_dir + File::SEPARATOR
      raise OwnershipError, "write target is outside AI Environment Optimizer data" unless expanded.start_with?(prefix)
      raise OwnershipError, "refusing to replace a symlink" if File.symlink?(expanded)
    end

    def owned?
      owned_manifest? || owned_legacy_state?
    end

    # Before 0.4, schedule and maintenance could run without setup, so a folder can hold
    # only a launcher, logs, and a receipt. The launcher or receipt must prove it is ours.
    def owned_legacy_state?
      folders = Dir.children(data_dir) - [".DS_Store"]
      return false unless (folders - %w[bin logs reports]).empty?
      return false if folders.any? { |name| File.symlink?(File.join(data_dir, name)) }

      bin_dir = File.join(data_dir, "bin")
      launchers = folders.include?("bin") ? Dir.children(bin_dir) - [".DS_Store"] : []
      return false unless launchers.all? { |name| Scheduler.launcher?(File.join(bin_dir, name)) }

      launchers.any? || !Maintenance.latest_receipt(data_dir).nil?
    rescue InternalError, OwnershipError
      false
    end

    def owned_manifest?
      return false unless File.file?(manifest_path) && !File.symlink?(manifest_path)

      manifest = JSON.parse(File.binread(manifest_path))
      manifest.is_a?(Hash) && ([PRODUCT_ID] + LEGACY_PRODUCT_IDS).include?(manifest["owner"])
    rescue JSON::ParserError
      false
    end

    def write_manifest
      manifest = {
        "schema_version" => 1,
        "owner" => PRODUCT_ID,
        "version" => VERSION,
        "files" => [File.basename(path), File.basename(manifest_path)]
      }
      atomic_write(manifest_path, JSON.pretty_generate(manifest) + "\n", 0o600)
    end
  end
end
