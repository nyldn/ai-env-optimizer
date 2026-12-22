# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "securerandom"
require "time"
require "tmpdir"

module AIOptimizer
  # Mole finds what can go; this class moves only what the user approved to the Trash.
  # Mole's own cleanup deletes for good and empties the Trash, so it is never run.
  class DiskCleanup
    MINIMUM_VERSION = "1.77.0" # the first version whose list was tested
    MOLE_LIST = %w[.config mole clean-list.txt].freeze
    APPROVAL_LIST = "disk-preview.json"
    LIST_SECONDS = 3600
    UNITS = { "B" => 1, "KB" => 1000, "MB" => 1000**2, "GB" => 1000**3, "TB" => 1000**4 }.freeze
    # Only Mole's own section names are repeated; any other text could be private.
    SECTIONS = ["App caches", "App leftovers", "Apple Silicon updates", "Application Support", "Apps & utilities", "Browsers",
                "Cloud & Office", "Developer tools", "Device backups & firmware", "External volume", "Large files",
                "Project artifacts", "System", "Time Machine", "User essentials", "Virtualization"].freeze
    # Mole can write only its own folders and temporary files, has no network, and cannot ask
    # Finder or launchd to act for it. It cannot see the Trash, so nothing recoverable is listed.
    # The two patterns are the temporary files of the system's bash and mktemp, which ignore TMPDIR.
    SANDBOX = <<~'PROFILE'
      (version 1)
      (allow default)
      (deny network*)
      (deny appleevent-send)
      (deny job-creation)
      (deny process-exec* (literal "/bin/launchctl") (literal "/usr/bin/osascript") (literal "/usr/bin/open") (literal "/usr/bin/sudo"))
      (deny file-write*)
      (allow file-write* (subpath (param "TEMPORARY")) (subpath (param "CONFIG")) (subpath (param "LOGS")) (literal (param "DOTCONFIG"))
        (literal "/dev/null") (literal "/dev/tty") (subpath "/dev/fd") (literal "/private/var/tmp")
        (require-all (subpath "/private/var/tmp") (regex #"/sh-thd-[0-9]+$"))
        (require-all (subpath "/private/var/folders") (regex #"/T/tmp\.[A-Za-z0-9]+$")))
      (deny file-read* (subpath (param "TRASH")))
    PROFILE

    UNSEARCHED = "a folder in ~/.claude, ~/.codex, ~/.claude-mem, ~/.gemini, ~/Library/LaunchAgents, or the Claude app's data " \
      "could not be read, so what it protects is unknown; repair its permissions, then retry"

    Item = Struct.new(:path, :section, :bytes, :dev, :ino)
    # Another run holds the lock, which is no fault.
    class Busy < InternalError; end

    def initialize(home:, data_dir:, runner:, executable:, clock: -> { Time.now })
      @home = File.realpath(home)
      @data_dir = File.expand_path(data_dir)
      @runner = runner
      @executable = executable
      @clock = clock
    end

    # Saves the exact items, with their identity, for the user to read. The token stands for that list.
    def preview
      raise InternalError, "Mole is not installed; run brew install mole" unless @executable

      config = Config.new(data_dir: @data_dir)
      config.claim
      if StorageWalk.present?(approval_path) && !File.binread(approval_path, 20).to_s.start_with?("[\n{\"previewed_at\":")
        raise OwnershipError, "#{APPROVAL_LIST} in the data folder is not a saved preview; move it elsewhere, then retry"
      end
      exclusively { save_preview(config) }
    end

    # Moves the items of the approved list. One that changed place, was replaced, disappeared,
    # or is protected by now is left alone.
    def apply(token)
      raise InternalError, "no disk preview was found; run ai-env-optimizer disk" unless File.file?(approval_path)

      exclusively { move_approved(token) }
    end

    private

    # Two runs would share Mole's list, which belongs to the home folder, whatever the data folder is.
    def exclusively
      File.open(@home) do |folder|
        raise Busy, "another disk preview or cleanup is running; try again when it is done" unless folder.flock(File::LOCK_EX | File::LOCK_NB)

        yield
      end
    end

    # The time and the random value make every token new, so a later preview cannot renew an old one.
    def save_preview(config)
      listed = parse(mole_list)
      items = movable(listed)
      heading = JSON.generate("previewed_at" => @clock.call.getutc.iso8601, "nonce" => SecureRandom.hex(8))
      text = "[\n#{[heading, *items.map { |item| JSON.generate(item.to_h) }].join(",\n")}\n]\n"
      config.atomic_write(approval_path, text, 0o600)
      {
        "status" => "complete",
        "items" => items.length,
        "reclaimable_bytes" => bytes(items),
        "unknown_sizes" => unknown_sizes(items),
        "left_out" => listed.length - items.length,
        "sections" => items.group_by(&:section).map { |name, group| { "name" => name, "items" => group.length, "bytes" => bytes(group) } },
        "token" => Digest::SHA256.hexdigest(text)
      }
    end

    def move_approved(token)
      text = File.binread(approval_path)
      heading, *rows = JSON.parse(text) if Digest::SHA256.hexdigest(text) == token
      fresh = heading && (@clock.call - Time.iso8601(heading.fetch("previewed_at"))).between?(-1, LIST_SECONDS)
      raise InternalError, "disk preview expired; run ai-env-optimizer disk again" unless fresh

      approved = rows.map { |row| Item.new(*row.values_at(*Item.members.map(&:to_s))) }
      items = movable(approved)
      raise InternalError, "nothing in the preview can be moved" if items.empty?

      folder = "ai-env-optimizer-disk-#{@clock.call.utc.strftime("%Y%m%dT%H%M%SZ")}-#{token[0, 12]}"
      destination = File.join(trash, folder)
      create_destination(destination)
      moved = items.select { |item| move(item, destination) }
      if moved.empty?
        remove_empty_folders(destination)
        raise InternalError, "macOS did not allow any item to be moved; nothing changed"
      end
      FileUtils.rm_f(approval_path) # it holds private paths and has served its purpose
      {
        "status" => "moved_to_trash", "trash_folder" => folder, "moved_items" => moved.length,
        "moved_bytes" => bytes(moved), "unknown_sizes" => unknown_sizes(moved), "skipped_items" => approved.length - moved.length
      }
    end

    def trash
      File.join(@home, ".Trash")
    end

    def approval_path
      File.join(@data_dir, APPROVAL_LIST)
    end

    def bytes(items)
      items.map(&:bytes).compact.sum
    end

    def unknown_sizes(items)
      items.count { |item| item.bytes.nil? }
    end

    def mole_list
      path = File.join(@home, *MOLE_LIST)
      Dir.mktmpdir("ai-env-optimizer") do |folder|
        temporary = File.realpath(folder)
        require_supported(run_mole(["--version"], temporary, 10))
        before = version_of(path)
        result = run_mole(["clean", "--dry-run"], temporary, 600)
        raise InternalError, "Mole's preview failed; run mo clean --dry-run in Terminal to see why" unless result.success?
        raise InternalError, "Mole did not write a new preview" if [nil, before].include?(version_of(path))
      end
      File.binread(path)
    end

    def version_of(path)
      stat = File.stat(path)
      [stat.ino, stat.mtime, stat.size] if stat.file?
    rescue Errno::ENOENT
      nil
    end

    def require_supported(result)
      version = result.stdout.to_s[/^Mole version (\d+(?:\.\d+){1,2})\s*$/, 1] if result.success?
      return if version && Gem::Version.new(version) >= Gem::Version.new(MINIMUM_VERSION)

      raise InternalError, "Mole #{MINIMUM_VERSION} or later is needed; run brew upgrade mole"
    end

    def run_mole(arguments, temporary, timeout)
      dotconfig = File.join(@home, ".config")
      created = !File.exist?(dotconfig)
      dotconfig = File.realpath(dotconfig) unless created
      settings = File.join(dotconfig, "mole")
      parameters = {
        "TRASH" => trash, "DOTCONFIG" => created ? dotconfig : settings, "TEMPORARY" => temporary,
        "CONFIG" => settings, "LOGS" => File.join(@home, "Library", "Logs", "mole")
      }
      sandbox = ["/usr/bin/sandbox-exec"] + parameters.flat_map { |name, value| ["-D", "#{name}=#{value}"] } + ["-p", SANDBOX]
      @runner.run(sandbox + [@executable] + arguments, timeout: timeout,
                                                       env: { "HOME" => @home, "TMPDIR" => temporary, "MOLE_DRY_RUN" => "1" })
    end

    # A name with a line break could pass for another path, so it stops the cleanup.
    def parse(text)
      text = text.dup.force_encoding(Encoding::UTF_8)
      raise InternalError, "Mole's preview could not be read" unless text.valid_encoding?

      raise InternalError, "Mole did not write a new preview" if text.strip.empty?

      section = "Other"
      items = text.split("\n").each_with_object([]) do |line, found|
        case line
        when "", /\A#/ then next
        when /\A=== (.+) ===\z/ then section = SECTIONS.include?(Regexp.last_match(1)) ? Regexp.last_match(1) : "Other"
        when %r{\A(/.+)  # (?:size unknown|(\d+(?:\.\d+)?)(B|KB|MB|GB|TB))(?:, .*)?\z}
          path, amount, unit = Regexp.last_match.captures
          found << Item.new(path, section, amount && (amount.to_f * UNITS.fetch(unit)).round)
        else raise InternalError, "Mole's preview could not be read"
        end
      end
      raise InternalError, "Mole's preview could not be read" if broken_name?(items)

      items
    end

    # Whether an item is only the first part of a longer name. The rest of that name, after a line
    # break in it or in a folder inside it, could look like an item of its own.
    def broken_name?(items)
      items.group_by { |item| File.dirname(item.path) }.any? do |folder, group|
        names = Dir.children(folder).select { |name| name.include?("  # ") }
        group.any? { |item| names.any? { |name| name.start_with?("#{File.basename(item.path)}  # ") } }
      rescue SystemCallError
        false # nothing in this folder can be moved either
      end
    end

    # Leaves out what is inside another listed item, and everything that must stay.
    def movable(items)
      sources = StorageCatalog.new(home: @home, data_dir: @data_dir).sources
      links = protected_links(sources)
      protected_paths = sources.reject(&:cleanup_eligible?).map { |source| source.resolve(home: @home, data_dir: @data_dir) }
      protected_paths += [@data_dir, trash, File.dirname(File.join(@home, *MOLE_LIST)), File.expand_path("../..", __dir__)]
      protected_paths += [".claude.json", ".gemini", "Library/LaunchAgents"].flat_map do |name|
        links_in(File.join(@home, name))
      end
      protected_paths |= protected_paths.select { |path| File.exist?(path) }.map { |path| File.realpath(path) }
      # Compared by identity, because names can differ in letter case on a Mac volume.
      kept = StorageWalk.identities(protected_paths)
      holders = StorageWalk.identities(protected_paths.flat_map { |path| ancestors(path) })
      links.map(&:first).each do |target, *above|
        kept[target] = true if target
        above.each { |folder| holders[folder] = true }
      end
      device = File.stat(@home).dev
      chosen = {}
      items.sort_by { |item| item.path.length }.select do |item|
        next false unless item.path == File.expand_path(item.path) && item.path.start_with?(@home + File::SEPARATOR)

        own = identity(item)
        next false if own.nil? || own.first != device || kept.key?(own) || holders.key?(own) || chosen.key?(own)
        next false if StorageWalk.identities(ancestors(item.path)).keys.any? { |parent| kept.key?(parent) || chosen.key?(parent) }

        item.dev, item.ino = own
        chosen[own] = true
      end
    end

    # The location itself and every link in it, at any depth.
    def links_in(path)
      found = [path]
      root = File.exist?(path) ? File.realpath(path) : path
      StorageWalk.each(root) { |entry, stat| found << entry if stat.symlink? }
      found
    rescue SystemCallError
      raise InternalError, UNSEARCHED
    end

    def protected_links(sources)
      CleanupPlanner.new(sources: sources, home: @home, data_dir: @data_dir).protected_links
    rescue OwnershipError
      raise InternalError, UNSEARCHED
    end

    def ancestors(path)
      found = []
      found << (path = File.dirname(path)) until path == File::SEPARATOR
      found
    end

    # Nothing for a link, for an item reached through one, and for one that replaced the approved item.
    def identity(item)
      folder = File.dirname(item.path)
      return nil unless File.realpath(folder) == folder

      stat = File.lstat(item.path)
      own = [stat.dev, stat.ino]
      own unless stat.symlink? || (item.ino && own != [item.dev, item.ino])
    rescue SystemCallError
      nil
    end

    def create_destination(destination)
      raise OwnershipError, "Trash root must not be a symlink" if File.symlink?(trash)

      Dir.mkdir(destination, 0o700)
      TemporaryFile.remove_access_lists(destination)
    rescue SystemCallError
      raise InternalError, "a folder in the Trash could not be created; nothing was moved"
    end

    # Items keep their place relative to the home folder, so that they can be put back.
    def move(item, destination)
      return false unless identity(item)

      target = File.join(destination, item.path.delete_prefix(@home + File::SEPARATOR))
      FileUtils.mkdir_p(File.dirname(target), mode: 0o700)
      File.rename(item.path, target)
      true
    rescue SystemCallError
      false
    end

    # Deepest first; rmdir refuses a folder that holds anything.
    def remove_empty_folders(root)
      folders = []
      StorageWalk.each(root) { |path, stat| folders << path if stat.directory? }
      folders.reverse_each { |path| Dir.rmdir(path) }
    rescue SystemCallError
      nil
    end
  end
end
