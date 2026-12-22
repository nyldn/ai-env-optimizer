# frozen_string_literal: true

require "digest"
require "fileutils"
require "time"

module AIOptimizer
  # Mole finds what can go; this class moves only what the user approved to the Trash.
  # Mole's own cleanup deletes for good and empties the Trash, so it is never run.
  class DiskCleanup
    MINIMUM_VERSION = "1.77.0" # the first version whose list was tested
    LIST = %w[.config mole clean-list.txt].freeze
    LIST_SECONDS = 3600
    UNITS = { "B" => 1, "KB" => 1000, "MB" => 1000**2, "GB" => 1000**3, "TB" => 1000**4 }.freeze
    # The preview runs without network access and cannot change files outside Mole's own folders.
    # It cannot see the Trash either, so nothing recoverable is ever listed.
    SANDBOX = <<~PROFILE
      (version 1)
      (allow default)
      (deny network*)
      (deny file-write* (subpath (param "HOME")) (subpath "/Users") (subpath "/Library")
        (subpath "/Applications") (subpath "/opt") (subpath "/usr") (subpath "/Volumes"))
      (allow file-write* (subpath (param "CONFIG")) (subpath (param "LOGS")) (literal (param "DOTCONFIG")))
      (deny file-read* (subpath (param "TRASH")))
    PROFILE

    Item = Struct.new(:path, :section, :bytes)

    def initialize(home:, data_dir:, runner:, executable:, clock: -> { Time.now })
      @home = File.realpath(home)
      @data_dir = File.expand_path(data_dir)
      @runner = runner
      @executable = executable
      @clock = clock
    end

    def preview
      require_mole
      started = @clock.call
      result = @runner.run(sandboxed([@executable, "clean", "--dry-run"]), timeout: 600, env: { "HOME" => @home, "MOLE_DRY_RUN" => "1" })
      raise InternalError, "Mole's preview failed; run mo clean --dry-run in Terminal to see why" unless result.success?

      text = read_list
      raise InternalError, "Mole did not write a new preview" if File.mtime(list_path) < started - 1

      items = movable(parse(text))
      {
        "status" => "complete",
        "items" => items.length,
        "reclaimable_bytes" => items.sum(&:bytes),
        "sections" => items.group_by(&:section).map { |name, group| { "name" => name, "items" => group.length, "bytes" => group.sum(&:bytes) } },
        "token" => Digest::SHA256.hexdigest(text)
      }
    end

    # Moves the items of the approved list. One that changed place, disappeared, or is protected is left alone.
    def apply(token)
      text = read_list
      fresh = (@clock.call - File.mtime(list_path)).between?(-1, LIST_SECONDS)
      raise InternalError, "disk preview expired; run ai-env-optimizer disk again" unless fresh && Digest::SHA256.hexdigest(text) == token

      listed = parse(text)
      items = movable(listed)
      raise InternalError, "nothing in the preview can be moved" if items.empty?

      folder = "ai-env-optimizer-disk-#{@clock.call.utc.strftime("%Y%m%dT%H%M%SZ")}-#{token[0, 12]}"
      destination = File.join(trash, folder)
      create_destination(destination)
      moved = items.select { |item| move(item, destination) }
      Dir.rmdir(destination) if moved.empty? && Dir.children(destination).empty?
      raise InternalError, "macOS did not allow any item to be moved; nothing changed" if moved.empty?

      {
        "status" => "moved_to_trash", "trash_folder" => folder, "moved_items" => moved.length,
        "moved_bytes" => moved.sum(&:bytes), "skipped_items" => listed.length - moved.length
      }
    end

    private

    def trash
      File.join(@home, ".Trash")
    end

    def list_path
      File.join(@home, *LIST)
    end

    def require_mole
      raise InternalError, "Mole is not installed; run brew install mole" unless @executable

      version = @runner.run([@executable, "--version"], timeout: 10).stdout.to_s[/^Mole version (\d+(?:\.\d+){1,2})\s*$/, 1]
      return if version && Gem::Version.new(version) >= Gem::Version.new(MINIMUM_VERSION)

      raise InternalError, "Mole #{MINIMUM_VERSION} or later is needed; run brew upgrade mole"
    end

    def sandboxed(command)
      dotconfig = File.join(@home, ".config")
      dotconfig = File.realpath(dotconfig) if File.exist?(dotconfig)
      parameters = {
        "HOME" => @home, "TRASH" => trash, "DOTCONFIG" => dotconfig,
        "CONFIG" => File.join(dotconfig, "mole"), "LOGS" => File.join(@home, "Library", "Logs", "mole")
      }
      ["/usr/bin/sandbox-exec"] + parameters.flat_map { |name, value| ["-D", "#{name}=#{value}"] } + ["-p", SANDBOX] + command
    end

    def read_list
      raise InternalError, "no disk preview was found; run ai-env-optimizer disk" unless File.file?(list_path)

      File.binread(list_path)
    end

    # A name with a line break could pass for another path, so any line of an unknown form stops the cleanup.
    def parse(text)
      text = text.dup.force_encoding(Encoding::UTF_8)
      raise InternalError, "Mole's preview could not be read" unless text.valid_encoding?

      section = nil
      text.split("\n").each_with_object([]) do |line, items|
        case line
        when "", /\A#/ then next
        when /\A=== (.+) ===\z/ then section = Regexp.last_match(1)
        when %r{\A(/.+)  # (?:size unknown|(\d+(?:\.\d+)?)(B|KB|MB|GB|TB))(?:, .*)?\z}
          path, amount, unit = Regexp.last_match.captures
          items << Item.new(path, section, amount ? (amount.to_f * UNITS.fetch(unit)).round : 0)
        else raise InternalError, "Mole's preview could not be read"
        end
      end
    end

    # Leaves out what is inside another listed item, and everything that must stay.
    def movable(items)
      sources = StorageCatalog.new(home: @home, data_dir: @data_dir).sources
      raise InternalError, "the home folder could not be listed, so protected data could be missed" if sources.any?(&:unavailable?)

      protected_paths = sources.reject(&:cleanup_eligible?).map { |source| source.resolve(home: @home, data_dir: @data_dir) }
      protected_paths += [@data_dir, trash, File.dirname(list_path)]
      protected_paths |= protected_paths.select { |path| File.exist?(path) }.map { |path| File.realpath(path) }
      # Compared by identity, because names can differ in letter case on a Mac volume.
      kept = StorageWalk.identities(protected_paths)
      holders = StorageWalk.identities(protected_paths.flat_map { |path| ancestors(path) })
      home_identity = identity(@home)
      device = File.stat(trash).dev
      chosen = {}
      items.sort_by { |item| item.path.length }.select do |item|
        next false unless item.path == File.expand_path(item.path) && item.path.start_with?(@home + File::SEPARATOR)

        stat = File.lstat(item.path)
        parents = ancestors(File.realpath(File.dirname(item.path)), itself: true).map { |path| identity(path) }
        own = [stat.dev, stat.ino]
        next false if stat.symlink? || stat.dev != device || kept.key?(own) || holders.key?(own) || own == home_identity
        next false unless parents.include?(home_identity)
        next false if parents.any? { |parent| kept.key?(parent) || chosen.key?(parent) }

        chosen[own] = true
      rescue SystemCallError
        false
      end
    rescue Errno::ENOENT, Errno::EACCES, Errno::EPERM
      raise InternalError, "the Trash could not be found"
    end

    def ancestors(path, itself: false)
      found = itself ? [path] : []
      found << (path = File.dirname(path)) until path == File::SEPARATOR
      found
    end

    def identity(path)
      stat = File.lstat(path)
      [stat.dev, stat.ino]
    end

    def create_destination(destination)
      raise OwnershipError, "Trash root must not be a symlink" if File.symlink?(trash)

      Dir.mkdir(destination, 0o700)
    rescue SystemCallError
      raise InternalError, "a folder in the Trash could not be created; nothing was moved"
    end

    # Items keep their place relative to the home folder, so that they can be put back.
    def move(item, destination)
      target = File.join(destination, item.path.delete_prefix(@home + File::SEPARATOR))
      FileUtils.mkdir_p(File.dirname(target), mode: 0o700)
      File.rename(item.path, target)
      true
    rescue SystemCallError
      false
    end
  end
end
