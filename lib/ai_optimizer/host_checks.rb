# frozen_string_literal: true

require "etc"
require "json"

module AIOptimizer
  # The current user's launch agents. Only labels and the names of environment
  # variables are read; plutil never prints a value. Nil stands for what could not be read.
  class LaunchAgents
    Agent = Struct.new(:label, :environment_names)

    def initialize(context)
      @context = context
    end

    def all
      folder = File.join(@context.home, "Library", "LaunchAgents")
      return [] unless StorageWalk.present?(folder)

      Dir.children(folder).sort.select { |name| name.end_with?(".plist") }.map do |name|
        path = File.join(folder, name)
        label = extract(path, "Label")
        # Some apps leave a valid file without a label. launchd cannot load it, so it is no job.
        next if label == [] && @context.runner.run(["/usr/bin/plutil", "-lint", "-s", path], timeout: 5).success?

        Agent.new(label&.first, extract(path, "EnvironmentVariables"))
      end.compact
    rescue SystemCallError
      [Agent.new(nil, nil)] # the folder itself
    end

    private

    # Prints a string as it is, and a dictionary as its keys, one per line.
    def extract(path, key)
      result = @context.runner.run(["/usr/bin/plutil", "-extract", key, "raw", "-o", "-", path], timeout: 5)
      return result.stdout.to_s.split("\n") if result.success? && !result.incomplete

      [] if (result.stdout.to_s + result.stderr.to_s).include?("No value at that key path")
    end
  end

  # Whether this Mac comes back by itself after a restart or a power failure. On a Mac that
  # somebody sits at, these are choices, so they are a problem only after setup --unattended.
  class RestartCheck
    ID_PREFIXES = %w[host.restart].freeze

    def initialize(context)
      @context = context
    end

    def call
      power = power_settings
      updates = setting("/Library/Preferences/com.apple.SoftwareUpdate", "AutomaticallyInstallMacOSUpdates")
      problems = []
      problems << "it sleeps while on AC power" if power && power["sleep"] != "0"
      problems << "it stays off after a power failure" if power && power["autorestart"] == "0"
      problems << "it installs macOS updates, and restarts for them, by itself" if updates == "1"
      status = if !@context.unattended
                 "info"
               elsif problems.any?
                 "warn"
               else
                 power.nil? || updates.is_a?(Symbol) ? "unknown" : "pass"
               end
      [Finding.new(
        id: "host.restart", category: "host", status: status,
        message: "Restart behavior inspected",
        detail: [power ? nil : "Power settings could not be read.", sentence(problems), restart_note(power), update_note(updates), login_note].compact.join(" "),
        remediation: remediation(status, power),
        required: false, affects: ["macos"]
      )]
    end

    def required?
      false
    end

    private

    def output(*command)
      result = @context.runner.run(command, timeout: 5)
      result.stdout.to_s.strip if result.success?
    end

    # The value, or :unset or :unreadable. defaults reports a missing key as a failure.
    def setting(domain, key)
      result = @context.runner.run(["/usr/bin/defaults", "read", domain, key], timeout: 5)
      if result.success?
        value = result.stdout.to_s.strip
        return value.empty? ? :unset : value
      end
      result.stderr.to_s.match?(/does not exist|Could not find key/) ? :unset : :unreadable
    end

    def power_settings
      section = output("/usr/bin/pmset", "-g", "custom").to_s[/^AC Power:\n((?:[ \t].*(?:\n|\z))+)/, 1]
      settings = section.to_s.scan(/^\s*([a-z]+)[ \t]+(\d+)/).to_h
      settings if settings.key?("sleep")
    end

    def sentence(problems)
      problems.empty? ? nil : "This Mac needs attention if it runs alone: #{problems.join("; ")}."
    end

    def restart_note(power)
      "macOS does not report whether it restarts after a power failure." if power && !power.key?("autorestart")
    end

    def update_note(updates)
      case updates
      when :unset then "Whether macOS installs updates by itself is not set, so its own default applies."
      when :unreadable then "Whether macOS installs updates by itself could not be read."
      end
    end

    # The account name that defaults prints is discarded.
    def login_note
      vault = output("/usr/bin/fdesetup", "status").to_s
      return "FileVault is on, so after a restart someone must unlock the disk before launch agents run." if vault.include?("FileVault is On")
      return "FileVault status could not be read, so whether launch agents run again after a restart is unknown." unless vault.include?("FileVault is Off")

      case setting("/Library/Preferences/com.apple.loginwindow", "autoLoginUser")
      when :unset then "After a restart, launch agents run only once someone logs in."
      when :unreadable then "Automatic login could not be read, so whether launch agents run again after a restart is unknown."
      else "Automatic login is on, so launch agents run again after a restart."
      end
    end

    def remediation(status, power)
      case status
      when "warn"
        "Change these in System Settings > Energy and General > Software Update, or run ai-env-optimizer setup --no-unattended if somebody uses this Mac."
      when "unknown"
        power ? "Turn automatic macOS updates on or off in System Settings > General > Software Update, then retry." : "Run /usr/bin/pmset -g custom in Terminal, then retry."
      when "info" then "If this Mac runs without anybody at it, run ai-env-optimizer setup --unattended to be warned about these settings."
      end
    end
  end

  # An API key takes the place of a subscription login without saying so.
  class BillingCheck
    ID_PREFIXES = %w[billing.].freeze
    KEYS = %w[ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CODEX_API_KEY].freeze

    def initialize(context)
      @context = context
    end

    def call
      agents = @context.launch_agents.map { |agent| agent.environment_names.to_a & KEYS }.reject(&:empty?)
      settings, unreadable = provider_settings
      damaged = @context.launch_agents.count { |agent| agent.label.nil? || agent.environment_names.nil? }
      unreadable << "#{damaged} launch agent #{damaged == 1 ? "file" : "files"}" if damaged.positive?
      places = []
      places << "this environment" unless (@context.environment_names & KEYS).empty?
      places << "#{agents.length} launch #{agents.length == 1 ? "agent" : "agents"}" unless agents.empty?
      places.concat(settings)
      detail = if places.empty?
                 "None found."
               else
                 names = ((@context.environment_names & KEYS) + agents.flatten).uniq.sort
                 "Found in #{places.join(", ")}#{": #{names.join(", ")}" unless names.empty?}. Work started there can be billed to the API instead of your subscription."
               end
      detail += " #{unreadable.join(" and ")} could not be read." unless unreadable.empty?
      warn = !(places.empty? && unreadable.empty?)
      [Finding.new(
        id: "billing.api_keys", category: "billing", status: warn ? "warn" : "pass",
        message: "Settings that replace a subscription login inspected",
        detail: "#{detail} Values are not reported. Keys set in project settings, in shell profiles, or inside scripts are not found.",
        remediation: if !places.empty?
                       "Remove the key where you want to use your Claude or ChatGPT subscription. Ignore this if you meant to pay through the API."
                     elsif warn
                       "Repair the settings, or the files in ~/Library/LaunchAgents that plutil -lint rejects, then rerun ai-env-optimizer doctor."
                     end,
        required: false, affects: %w[claude codex agy]
      )]
    end

    def required?
      false
    end

    private

    def provider_settings
      found = []
      unreadable = []
      { "Claude Code settings" => [".claude", "settings.json"],
        "Antigravity settings" => [".gemini", "antigravity-cli", "settings.json"] }.each do |label, parts|
        path = File.join(@context.home, *parts)
        next unless StorageWalk.present?(path)

        raise ConfigError, "settings are not a regular file" unless File.stat(path).file?

        settings = JSON.parse(File.read(path, encoding: "BOM|UTF-8"))
        raise ConfigError, "settings root must be an object" unless settings.is_a?(Hash)

        environment = settings["env"].is_a?(Hash) ? settings["env"].reject { |_name, value| value.to_s.empty? }.keys : []
        found << label if !settings["apiKeyHelper"].to_s.empty? || settings["modelProvider"] == "gemini" || !(environment & KEYS).empty?
      rescue JSON::ParserError, ConfigError, ArgumentError, SystemCallError
        unreadable << label
      end
      [found, unreadable]
    end
  end

  # Launch agents that ended with an error and are not running again.
  class BackgroundJobsCheck
    ID_PREFIXES = %w[host.background_jobs].freeze
    OWN_LABELS = [Scheduler::LABEL, "homebrew.mxcl.ai-optimizer"].freeze
    # A wait status: an exit code times 256, or a signal. launchd stops jobs, also idle ones, with SIGTERM and SIGKILL.
    STOPPED = %w[0 9 15].freeze
    NOT_LOADED = 113

    def initialize(context)
      @context = context
    end

    def call
      damaged, readable = @context.launch_agents.map(&:label).partition(&:nil?)
      states = readable.uniq.reject { |label| OWN_LABELS.include?(label) }.map { |label| state(label) }
      failed = states.count(:failed)
      unchecked = states.count(:unchecked) + damaged.length
      loaded = failed + states.count(:fine)
      status = if failed.positive?
                 "warn"
               else
                 unchecked.zero? ? "pass" : "unknown"
               end
      [Finding.new(
        id: "host.background_jobs", category: "host", status: status,
        message: "Background jobs inspected",
        detail: "#{failed} of #{loaded} loaded launch agents last ended with an error and are not running. " \
          "#{"#{unchecked} could not be checked. " if unchecked.positive?}Jobs that macOS stopped are not counted. Names are omitted; only ~/Library/LaunchAgents is checked.",
        remediation: if failed.positive?
                       "Run launchctl list, look for a Status other than 0 beside the jobs in ~/Library/LaunchAgents, then read that job's log."
                     elsif unchecked.positive?
                       "Run plutil -lint on the files in ~/Library/LaunchAgents, repair or remove the ones it rejects, then retry."
                     end,
        required: false, affects: ["launchd"]
      )]
    end

    def required?
      false
    end

    private

    # Asks for one label at a time, because the whole list exceeds the output limit.
    def state(label)
      return :unchecked if label.include?("redacted]") # the runner hides what looks like a secret

      result = @context.runner.run(["/bin/launchctl", "list", label], timeout: 5)
      status = result.stdout.to_s[/^\s*"LastExitStatus" = (-?\d+);/, 1]
      return :not_loaded if result.status == NOT_LOADED
      return :unchecked unless result.success? && status

      running = result.stdout.match?(/^\s*"PID" = \d+;/)
      running || STOPPED.include?(status) ? :fine : :failed
    end
  end

  # Login files that another account on this Mac could read.
  class CredentialFilesCheck
    ID_PREFIXES = %w[host.credential_files].freeze
    FILES = { /\A\.codex(-.+)?\z/ => "auth.json", /\A\.claude(-.+)?\z/ => ".credentials.json", /\A\.gemini\z/ => "oauth_creds.json" }.freeze
    # An access list can let another account in although the mode does not.
    ACCESS = /^ +\d+: (\S+) .*\ballow .*\b(?:read|write|append|writesecurity|chown)\b/.freeze

    def initialize(context)
      @context = context
    end

    def call
      paths = Dir.children(@context.home).flat_map do |folder|
        FILES.select { |pattern, _name| folder.match?(pattern) }.values.map { |name| File.join(@context.home, folder, name) }
      end
      states = paths.uniq { |path| real_path(path) }.map { |path| state(path) }.compact
      exposed = states.count(:exposed)
      unchecked = states.count(:unchecked)
      found = states.length - unchecked
      warn = (exposed + unchecked).positive?
      [Finding.new(
        id: "host.credential_files", category: "host", status: warn ? "warn" : "pass",
        message: "Login file permissions inspected",
        detail: "#{found} login #{found == 1 ? "file" : "files"} found; #{exposed} with permissions for other accounts or owned by one" \
          "#{"; #{unchecked} could not be checked" if unchecked.positive?}. Contents were not read. Logins kept in the Keychain are not counted.",
        remediation: warn ? "Look at auth.json in each ~/.codex folder, .credentials.json in each ~/.claude folder, and oauth_creds.json in ~/.gemini with ls -le. Own them, run chmod 600, and run chmod -N if an access list is shown." : nil,
        required: false, affects: %w[claude codex gemini]
      )]
    end

    def required?
      false
    end

    private

    # Two profile folders can lead to one file.
    def real_path(path)
      File.realpath(path)
    rescue SystemCallError
      path
    end

    def state(path)
      return nil unless StorageWalk.present?(path)

      stat = File.stat(path)
      return :unchecked unless stat.file?
      return :exposed unless stat.owned? && (stat.mode & 0o077).zero?

      listing = @context.runner.run(["/bin/ls", "-lde", File.realpath(path)], timeout: 5)
      return :unchecked unless listing.success?

      allowed = listing.stdout.to_s.scan(ACCESS).flatten - ["user:#{Etc.getpwuid(stat.uid)&.name}"]
      allowed.empty? ? :private : :exposed
    rescue SystemCallError
      :unchecked
    end
  end
end
