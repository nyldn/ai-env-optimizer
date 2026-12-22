# frozen_string_literal: true

require "json"

module AIOptimizer
  # The current user's launch agents. Only labels and the names of environment
  # variables are read; plutil never prints a value.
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
        label = extract(path, "Label").first
        Agent.new(label, extract(path, "EnvironmentVariables")) if label
      end.compact
    end

    private

    # Prints a string as it is, and a dictionary as its keys, one per line.
    def extract(path, key)
      result = @context.runner.run(["/usr/bin/plutil", "-extract", key, "raw", "-o", "-", path], timeout: 5)
      result.success? ? result.stdout.to_s.split("\n") : []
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
      updates = output("/usr/bin/defaults", "read", "/Library/Preferences/com.apple.SoftwareUpdate", "AutomaticallyInstallMacOSUpdates")
      problems = []
      problems << "it sleeps while on AC power" if power && power.fetch("sleep", "0") != "0"
      problems << "it stays off after a power failure" if power && power["autorestart"] == "0"
      problems << "it installs macOS updates, and restarts for them, by itself" if updates == "1"
      status = if !@context.unattended
                 "info"
               elsif power.nil?
                 "unknown"
               else
                 problems.empty? ? "pass" : "warn"
               end
      [Finding.new(
        id: "host.restart", category: "host", status: status,
        message: "Restart behavior inspected",
        detail: [power ? nil : "Power settings could not be read.", sentence(problems), restart_note(power), login_note].compact.join(" "),
        remediation: remediation(status),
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

    def power_settings
      section = output("/usr/bin/pmset", "-g", "custom").to_s[/^AC Power:\n((?:[ \t].*(?:\n|\z))+)/, 1]
      section&.scan(/^\s*([a-z]+)[ \t]+(\d+)/)&.to_h
    end

    def sentence(problems)
      problems.empty? ? nil : "This Mac needs attention if it runs alone: #{problems.join("; ")}."
    end

    def restart_note(power)
      "macOS does not report whether it restarts after a power failure." if power && !power.key?("autorestart")
    end

    # The account name that defaults prints is discarded.
    def login_note
      vault = output("/usr/bin/fdesetup", "status").to_s
      if vault.include?("FileVault is On")
        "FileVault is on, so after a restart someone must unlock the disk before launch agents run."
      elsif output("/usr/bin/defaults", "read", "/Library/Preferences/com.apple.loginwindow", "autoLoginUser")
        "Automatic login is on, so launch agents run again after a restart."
      else
        "After a restart, launch agents run only once someone logs in."
      end
    end

    def remediation(status)
      case status
      when "warn"
        "Change these in System Settings > Energy and General > Software Update, or run ai-env-optimizer setup --no-unattended if somebody uses this Mac."
      when "unknown" then "Run /usr/bin/pmset -g custom in Terminal, then retry."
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
      agents = @context.launch_agents.map { |agent| agent.environment_names & KEYS }.reject(&:empty?)
      settings, unreadable = provider_settings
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
        detail: "#{detail} Values were not read. Keys set in shell profiles or inside scripts are not found.",
        remediation: if !places.empty?
                       "Remove the key where you want to use your Claude or ChatGPT subscription. Ignore this if you meant to pay through the API."
                     elsif warn
                       "Repair the settings file, then rerun ai-env-optimizer doctor."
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

        environment = settings["env"].is_a?(Hash) ? settings["env"].keys : []
        found << label if settings["apiKeyHelper"] || settings["modelProvider"] == "gemini" || !(environment & KEYS).empty?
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
    STOPPED = "15" # SIGTERM, which is how launchd stops a job

    def initialize(context)
      @context = context
    end

    def call
      states = @context.launch_agents.map(&:label).uniq.reject { |label| OWN_LABELS.include?(label) }
                       .map { |label| state(label) }.compact
      failed = states.count(:failed)
      [Finding.new(
        id: "host.background_jobs", category: "host", status: failed.zero? ? "pass" : "warn",
        message: "Background jobs inspected",
        detail: "#{failed} of #{states.length} loaded launch agents last ended with an error and are not running. " \
          "Names are omitted; only ~/Library/LaunchAgents is checked.",
        remediation: failed.zero? ? nil : "Run launchctl list, look for a Status other than 0 beside the jobs in ~/Library/LaunchAgents, then read that job's log.",
        required: false, affects: ["launchd"]
      )]
    end

    def required?
      false
    end

    private

    # Asks for one label at a time, because the whole list exceeds the output limit.
    def state(label)
      result = @context.runner.run(["/bin/launchctl", "list", label], timeout: 5)
      status = result.stdout.to_s[/^\s*"LastExitStatus" = (-?\d+);/, 1]
      return nil unless result.success? && status

      running = result.stdout.match?(/^\s*"PID" = \d+;/)
      running || ["0", STOPPED].include?(status) ? :fine : :failed
    end
  end

  # Login files that another account on this Mac could read.
  class CredentialFilesCheck
    ID_PREFIXES = %w[host.credential_files].freeze
    PATTERNS = %w[.codex/auth.json .codex-*/auth.json .claude/.credentials.json .claude-*/.credentials.json .gemini/oauth_creds.json].freeze

    def initialize(context)
      @context = context
    end

    def call
      unchecked = 0
      modes = Dir.glob(PATTERNS, File::FNM_DOTMATCH, base: @context.home).uniq.map do |name|
        stat = File.stat(File.join(@context.home, name))
        stat.owned? && (stat.mode & 0o077).zero?
      rescue SystemCallError
        unchecked += 1
        nil
      end.compact
      exposed = modes.count(false)
      warn = (exposed + unchecked).positive?
      [Finding.new(
        id: "host.credential_files", category: "host", status: warn ? "warn" : "pass",
        message: "Login file permissions inspected",
        detail: "#{modes.length} login #{modes.length == 1 ? "file" : "files"} found; #{exposed} open to other accounts or owned by one" \
          "#{"; #{unchecked} could not be checked" if unchecked.positive?}. Contents were not read. Logins kept in the Keychain are not counted.",
        remediation: warn ? "Run chmod 600 on auth.json in ~/.codex, .credentials.json in ~/.claude, and oauth_creds.json in ~/.gemini, and make sure you own them." : nil,
        required: false, affects: %w[claude codex gemini]
      )]
    end

    def required?
      false
    end
  end
end
