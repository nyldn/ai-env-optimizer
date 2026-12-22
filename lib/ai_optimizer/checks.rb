# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"

module AIOptimizer
  class CheckContext
    attr_reader :home, :data_dir, :workspace_root, :path, :runner, :platform,
                :architecture, :macos_version, :application_roots, :environment_names, :unattended

    def initialize(home:, data_dir:, workspace_root:, path:, runner:,
                   platform:, architecture:, macos_version:, application_roots: [],
                   environment_names: [], unattended: false)
      @home = File.expand_path(home)
      @data_dir = File.expand_path(data_dir)
      @workspace_root = File.expand_path(workspace_root)
      @path = path.to_s
      @runner = runner
      @platform = platform.to_s
      @architecture = architecture.to_s
      @macos_version = macos_version.to_s
      @application_roots = application_roots.map { |root| File.expand_path(root) }.freeze
      @environment_names = environment_names
      @unattended = unattended
    end

    def launch_agents
      @launch_agents ||= LaunchAgents.new(self).all
    end

    def desktop_applications
      @desktop_applications ||= DesktopApplications.new(self)
    end

    def standalone_cli_paths(name)
      executable_paths(name).reject do |candidate|
        File.realpath(candidate).match?(%r{\.app/Contents/})
      rescue SystemCallError
        true
      end
    end

    def executable_paths(name)
      seen = {}
      path.split(File::PATH_SEPARATOR).each_with_object([]) do |directory, matches|
        # Relative entries mean the current folder, and a scan must not run a file from there.
        next unless directory.start_with?("/", "~/")

        candidate = File.expand_path(File.join(directory.sub(%r{\A~(?=/)}, home), name))
        next unless File.file?(candidate) && File.executable?(candidate)

        identity = begin
          File.realpath(candidate)
        rescue Errno::ENOENT, Errno::EACCES
          candidate
        end
        next if seen[identity]

        seen[identity] = true
        matches << candidate
      end
    end
  end

  class SystemCheck
    ID_PREFIXES = %w[system.].freeze

    def initialize(context)
      @context = context
    end

    def call
      supported_platform = @context.platform.downcase.include?("darwin")
      major = @context.macos_version.split(".").first.to_i
      supported_version = major >= 13
      version_known = @context.macos_version.match?(/\A\d+/)
      status = if supported_platform && !version_known
                 "unknown"
               else
                 supported_platform && supported_version ? "pass" : "fail"
               end
      message = { "pass" => "macOS is supported", "fail" => "macOS 13 or later is required",
                  "unknown" => "The macOS version could not be determined" }.fetch(status)
      [Finding.new(
        id: "system.macos", category: "system", status: status,
        message: message,
        detail: "macOS #{version_known ? @context.macos_version : "version unknown"}, #{@context.architecture}",
        remediation: { "fail" => "Run AI Environment Optimizer on macOS 13 or later.",
                       "unknown" => "Run /usr/bin/sw_vers in Terminal, then retry." }[status],
        required: true, affects: ["ai-env-optimizer"]
      )]
    end

    def required?
      true
    end
  end

  class ToolsCheck
    ID_PREFIXES = %w[tools.].freeze
    TOOLS = {
      "claude" => "Claude Code",
      "codex" => "Codex",
      "agy" => "Antigravity",
      "graphify" => "Graphify"
    }.freeze
    # Earlier versions have a published fault that matters on a Mac left to work alone.
    MINIMUM_VERSIONS = {
      "claude" => ["2.1.317", "can sign you out while checking the login"],
      "codex" => ["0.131.0", "can run a command from a copied Git folder outside the sandbox"],
      "agy" => ["1.5.27", "can sign you out when several jobs run at once"]
    }.freeze
    # Only a version number is reported; other output could name private paths.
    VERSION_NUMBER = /v?(\d{1,6}(?:\.\d{1,9}){1,2}(?:-(?:alpha|beta|rc|dev|nightly)(?:\.\d{1,9})?)?)(?:\+[\w.-]+)?/.freeze

    def initialize(context)
      @context = context
    end

    def call
      TOOLS.map { |command, label| inspect_tool(command, label) } +
        [inspect_claude_mem, inspect_atk, inspect_mole]
    end

    def required?
      false
    end

    private

    def inspect_tool(command, label)
      paths = %w[claude codex].include?(command) ? @context.standalone_cli_paths(command) : @context.executable_paths(command)
      id_name = command.tr("-", "_")
      if paths.empty?
        desktop = %w[claude codex].include?(command) && @context.desktop_applications.installed?(command)
        return Finding.new(
          id: "tools.#{id_name}.present", category: "tools", status: desktop || !%w[claude codex].include?(command) ? "info" : "warn",
          message: desktop ? "#{label} desktop is detected; no standalone CLI was found on PATH" : "#{label} CLI is not installed or not on PATH",
          remediation: desktop ? "Install the standalone #{command} CLI only for terminal diagnostics, scripts, or CI; desktop use does not require a PATH CLI." : remediation_for(command), required: false,
          affects: [command]
        )
      end

      result = @context.runner.run([paths.first, "--version"], timeout: 5)
      checked = result.success? && !result.incomplete
      output = checked ? result.stdout.to_s : ""
      # Only "NAME 1.2.3" or "1.2.3 (NAME)" is a version. Any other number could be private.
      version = output[/^#{command}(?:-cli)?(?: version)? #{VERSION_NUMBER}(?:[ \t]+\(.*\))?[ \t]*\r?$/i, 1] ||
                output[/^#{VERSION_NUMBER} \(#{label}\)[ \t]*\r?$/i, 1] ||
                (output.strip[/\A#{VERSION_NUMBER}\z/, 1] if command == "agy") # it prints nothing else
      minimum, fault = MINIMUM_VERSIONS[command]
      outdated = version && minimum && Gem::Version.new(version.delete_prefix("v")) < Gem::Version.new(minimum)
      duplicate_note = paths.length > 1 ? "; #{paths.length} PATH matches" : ""
      status = paths.length > 1 || !checked || outdated ? "warn" : "pass"
      remediation = if !checked
                      "Run #{command} --version in a terminal and repair the installation if it fails."
                    elsif outdated
                      "Update #{command} to #{minimum} or later. An earlier version #{fault}."
                    elsif paths.length > 1
                      "Ensure the preferred #{command} appears first; update or remove stale installations if needed."
                    end
      Finding.new(
        id: "tools.#{id_name}.present", category: "tools", status: status,
        message: if !checked
                   "#{label} was found, but its version check failed"
                 else
                   outdated ? "#{label} is older than #{minimum}" : "#{label} is available"
                 end,
        detail: "#{version || "version unavailable"}#{", so known faults were not looked for" if checked && minimum && !version}#{duplicate_note}",
        remediation: remediation,
        required: false, affects: [command]
      )
    end

    def remediation_for(command)
      case command
      when "claude"
        "Install Claude Desktop for interactive work, or the Claude Code CLI for terminal workflows. Neither is required by this optimizer."
      when "codex"
        "Install the Codex desktop app for interactive work, or the Codex CLI for terminal workflows. Neither is required by this optimizer."
      else
        "Install #{command} only if you want this optional integration."
      end
    end

    def inspect_atk
      executable = !@context.executable_paths("atk").empty? ||
                   !@context.executable_paths("agentation").empty?
      launch_agent = File.file?(
        File.join(@context.home, "Library", "LaunchAgents", "com.agentation.mcp-server.plist")
      )
      if executable || launch_agent
        Finding.new(
          id: "tools.atk.present", category: "tools", status: executable ? "pass" : "info",
          message: executable ? "Agentation (ATK) is available" : "Agentation (ATK) launch agent is configured",
          detail: "Detected through #{executable ? "its command, which was not run" : "a launch agent file only; it was not checked for a working installation"}; " \
            "endpoint values were not read.",
          required: false, affects: ["agentation"]
        )
      else
        Finding.new(
          id: "tools.atk.present", category: "tools", status: "info",
          message: "Agentation (ATK) was not detected",
          remediation: "Install Agentation only if you want this optional integration.",
          required: false, affects: ["agentation"]
        )
      end
    end

    # Not run, because even mole --version writes a log file.
    def inspect_mole
      found = !@context.executable_paths("mole").empty?
      Finding.new(
        id: "tools.mole.present", category: "tools", status: found ? "pass" : "info",
        message: found ? "Mole is available" : "Mole was not detected",
        detail: found ? "It was not run." : nil,
        remediation: found ? nil : "Run brew install mole to use ai-env-optimizer disk.",
        required: false, affects: ["mole"]
      )
    end

    def inspect_claude_mem
      paths = @context.executable_paths("claude-mem")
      return inspect_tool("claude-mem", "Claude-Mem") unless paths.empty?

      plugin_roots = [
        File.join(@context.home, ".claude", "plugins", "cache", "*", "claude-mem", "*", "*"),
        File.join(@context.home, ".codex", "plugins", "cache", "*", "claude-mem", "*", "*")
      ]
      installed = plugin_roots.any? do |pattern|
        Dir.glob(pattern).any?
      end
      if installed
        Finding.new(
          id: "tools.claude_mem.present", category: "tools", status: "pass",
          message: "Claude-Mem is available",
          detail: "Detected as a local plugin installation; it was not run.",
          required: false, affects: ["claude-mem"]
        )
      else
        Finding.new(
          id: "tools.claude_mem.present", category: "tools", status: "info",
          message: "Claude-Mem was not detected",
          remediation: "Install Claude-Mem only if you want this optional integration.",
          required: false, affects: ["claude-mem"]
        )
      end
    end
  end

  class MCPCheck
    ID_PREFIXES = %w[mcp.claude. mcp.codex.].freeze

    def initialize(context)
      @context = context
    end

    def call
      [mcp_finding("claude", "Claude Code") { claude_servers },
       mcp_finding("codex", "Codex") { codex_servers }]
    end

    def required?
      false
    end

    private

    # Each reader returns a count, a description, and a limitation or nil.
    def claude_servers
      @reading = "~/.claude/settings.json"
      settings = server_count(read_claude_json(File.join(@context.home, ".claude", "settings.json")))
      @reading = "~/.claude.json"
      state = read_claude_json(File.join(@context.home, ".claude.json"))
      projects = state.fetch("projects", {})
      raise ConfigError, "invalid project list" unless projects.is_a?(Hash)

      local = projects.values.compact.map { |project| server_count(project) }.select(&:positive?)
      shared, unreadable = shared_project_servers(projects.keys)
      counts = [server_count(state), local.sum, shared, settings]
      scopes = "#{counts[0]} user, #{counts[1]} local across #{plural(local.length, "project")}, " \
        "#{counts[2]} in distinct project .mcp.json files, #{counts[3]} in settings.json; a name used in several scopes is counted in each"
      limitation = "#{plural(unreadable, "project .mcp.json file")} could not be read" if unreadable.positive?
      [counts.sum, " (#{scopes})", limitation]
    end

    # Claude Code records every project it has opened, so no directory is searched.
    def shared_project_servers(projects)
      seen = {}
      unreadable = 0
      counts = projects.map do |project|
        path = File.join(project, ".mcp.json")
        next 0 unless StorageWalk.present?(path)

        stat = File.stat(path)
        next 0 if seen[[stat.dev, stat.ino]]

        seen[[stat.dev, stat.ino]] = true
        server_count(read_claude_json(path))
      rescue JSON::ParserError, ConfigError, SystemCallError
        unreadable += 1
        0
      end
      [counts.sum, unreadable]
    end

    # Follows a link as the provider does; a broken one is an error, not an empty file.
    def read_config(path)
      return nil unless StorageWalk.present?(path)
      raise ConfigError, "configuration is not a regular file" unless File.stat(path).file?

      File.read(path, encoding: "BOM|UTF-8")
    end

    def read_claude_json(path)
      text = read_config(path)
      return {} if text.nil?

      parsed = JSON.parse(text)
      raise ConfigError, "Claude configuration root must be an object" unless parsed.is_a?(Hash)

      parsed
    end

    def server_count(value)
      raise ConfigError, "invalid MCP server definitions" unless value.is_a?(Hash)

      servers = value.fetch("mcpServers", {})
      unless servers.is_a?(Hash) && servers.values.all? { |server| server.is_a?(Hash) }
        raise ConfigError, "invalid MCP server definitions"
      end

      servers.length
    end

    def codex_servers
      @reading = "~/.codex/config.toml"
      text = read_config(File.join(@context.home, ".codex", "config.toml"))
      [text ? CodexConfig.mcp_servers(text) : 0, "", nil]
    end

    def plural(count, noun)
      "#{count} #{noun}#{"s" unless count == 1}"
    end

    def mcp_finding(id_name, label)
      count, scopes, limitation = yield
      Finding.new(
        id: "mcp.#{id_name}.configured", category: "mcp", status: limitation ? "warn" : "info",
        message: "#{label} MCP inventory inspected",
        detail: "#{plural(count, "configured server")}#{scopes}#{"; #{limitation}" if limitation}. " \
          "Plugin, managed, and remote connector servers, and files outside the default locations, are not counted. Endpoint values were not read into the report.",
        remediation: limitation ? "Validate the #{label} MCP configuration; the count above is incomplete." : nil,
        required: false, affects: [id_name]
      )
    rescue JSON::ParserError, ConfigError, ArgumentError, SystemCallError
      Finding.new(
        id: "mcp.#{id_name}.parse", category: "mcp", status: "warn",
        message: "#{label} MCP configuration could not be parsed",
        detail: "#{@reading} is present but invalid, unreadable, or a link to a missing file.",
        remediation: "Check that the file, or the file it links to, exists and is readable; then validate it with the #{label} native doctor.",
        required: false, affects: [id_name], unchecked: ["mcp.#{id_name}.configured"]
      )
    end
  end

  class SkillsCheck
    ID_PREFIXES = %w[skills.].freeze

    def initialize(context)
      @context = context
    end

    def call
      roots = [
        File.join(@context.home, ".claude", "skills"),
        File.join(@context.home, ".codex", "skills"),
        File.join(@context.home, ".agents", "skills")
      ]
      files = []
      states = Hash.new(0)
      unavailable_links = 0
      unread = [] # skills whose SKILL.md could not be reached
      unread_root = false
      roots.each do |tool_root|
        # Codex keeps its bundled skills one level down, in .system.
        [tool_root, File.join(tool_root, ".system")].each do |root|
          next unless StorageWalk.present?(root)

          Dir.children(root).sort.each do |name|
            next if name == ".system"

            candidate = File.join(root, name)
            if unavailable_link?(candidate)
              unavailable_links += 1
              unread << [tool_root, name]
              next
            end
            skill_file = File.join(candidate, "SKILL.md")
            next unless File.directory?(candidate) && StorageWalk.present?(skill_file)

            files << [tool_root, skill_file, root == tool_root]
            states[frontmatter_state(skill_file, tool_root)] += 1
          rescue SystemCallError
            states[:unreadable] += 1
            unread << [tool_root, name]
          end
        rescue SystemCallError
          states[:unreadable] += 1 # one broken root must not hide the others
          unread_root = true
          break
        end
      end
      # Bundled skills are not the user's to change, so they are not compared.
      shared = files.select(&:last).group_by { |_root, file| File.basename(File.dirname(file)) }.values
                    .select { |matches| matches.map(&:first).uniq.length > 1 }
                    .map { |matches| matches.map { |match| match[1] } }
      linked, copied = shared.partition { |matches| matches.map { |file| file_identity(file) }.uniq.length == 1 }
      digests = copied.map { |matches| matches.map { |file| content_digest(file) } }
      # Two readable copies that differ are a proven difference, whatever a third one holds.
      divergent = digests.count { |copies| copies.compact.uniq.length > 1 }
      uncompared = digests.count { |copies| copies.include?(nil) && copies.compact.uniq.length <= 1 }
      # A copy that was not read could still differ from the one in another root.
      present = files.map { |root, file, _compared| [root, File.basename(File.dirname(file))] } + unread
      uncertain = unread_root || uncompared.positive? ||
                  unread.any? { |root, name| present.any? { |other, match| match == name && other != root } }
      unchecked = []
      unchecked << "skills.divergent_copies" if uncertain && divergent.zero?
      unchecked << "skills.linked_candidates" if unread_root && unavailable_links.zero?
      invalid, unreadable = states.values_at(:invalid, :unreadable)
      status = if (invalid + unreadable).positive?
                 "warn"
               elsif shared.any?
                 "info"
               else
                 "pass"
               end
      findings = [Finding.new(
        id: "skills.inventory", category: "skills", status: status,
        message: "Skill inventory inspected",
        detail: "#{files.length} skills, #{shared.length} names shared across tool roots " \
          "(#{linked.length} linked to one file, #{digests.length - divergent - uncompared} with matching SKILL.md, " \
          "#{divergent} with different SKILL.md, #{uncompared} not comparable), #{invalid} invalid frontmatter files, #{unreadable} unreadable files or folders. " \
          "A linked skill counts in each folder; plugin and project skills are not counted.",
        remediation: if invalid.positive?
                       "Fix invalid SKILL.md frontmatter before using those skills."
                     elsif unreadable.positive?
                       "Repair broken links and restore read permission in the skill folders."
                     end,
        required: false, affects: ["claude", "codex"], unchecked: unchecked
      )]
      if divergent.positive?
        noun = divergent == 1 ? "name has" : "names have"
        findings << Finding.new(
          id: "skills.divergent_copies", category: "skills", status: "info",
          message: "Some shared skills differ between tool roots",
          detail: "#{divergent} shared skill #{noun} different SKILL.md content; names were omitted. " \
            "Some installers write a different version for each tool on purpose.",
          remediation: "If a skill should be the same everywhere, compare its copies in ~/.claude/skills, " \
            "~/.codex/skills, and ~/.agents/skills.",
          required: false, affects: ["claude", "codex"]
        )
      end
      if unavailable_links.positive?
        noun = unavailable_links == 1 ? "directory" : "directories"
        findings << Finding.new(
          id: "skills.linked_candidates", category: "skills", status: "warn",
          message: "Some linked skill directories are unavailable",
          detail: "#{unavailable_links} linked skill #{noun} could not be used; paths were omitted.",
          remediation: "Repair or remove broken skill links, then rerun ai-env-optimizer doctor.",
          required: false, affects: ["claude", "codex"]
        )
      end
      findings
    end

    def required?
      false
    end

    private

    def unavailable_link?(path)
      return false unless File.symlink?(path)

      !File.directory?(File.realpath(path))
    rescue SystemCallError
      true
    end

    # A file deleted during the check keeps its own path and is then not comparable.
    def file_identity(path)
      stat = File.stat(path)
      [stat.dev, stat.ino]
    rescue SystemCallError
      path
    end

    # Opening anything but a regular file, such as a named pipe, could wait forever.
    def content_digest(path)
      return nil unless File.file?(path)

      Digest::SHA256.file(path).hexdigest
    rescue SystemCallError
      nil
    end

    def frontmatter_state(path, tool_root)
      return :unreadable unless File.file?(path)

      content = File.binread(path, 16_384).to_s.delete_prefix("\xEF\xBB\xBF".b).gsub("\r\n", "\n")
      claude = File.basename(File.dirname(tool_root)) == ".claude"
      # Claude Code needs no header: it falls back to the folder name and the first paragraph.
      return claude && content.match?(/\S/) ? :valid : :invalid unless content.start_with?("---\n")

      closing = content.index(/\n---[ \t]*(?:\n|\z)/, 3)
      return :invalid unless closing

      header = content[4...closing]
      required = %w[name description]
      required = required.select { |key| header.match?(/^(["']?)#{key}\1:/) } if claude
      empty = /(?:""|''|~|null|\[.*\]|\{.*\})[ \t]*(?:#|$)/i
      valid = required.all? { |key| header.match?(/^(["']?)#{key}\1:(?:[ \t]*|[ \t]*\n[ \t]+)(?!#{empty})[^\s#]/) }
      valid ? :valid : :invalid
    rescue SystemCallError
      :unreadable
    end
  end

  class ProductCheck
    ID_PREFIXES = %w[product.].freeze

    def initialize(context)
      @context = context
    end

    def call
      config = Config.new(data_dir: @context.data_dir, default_workspace_root: @context.workspace_root)
      if (problem = data_folder_problem(config))
        return [Finding.new(
          id: "product.config", category: "product", status: "fail",
          message: "The data folder #{problem}",
          detail: "Setup, evening runs, and cleanup refuse to write there.",
          remediation: "Move what is there elsewhere, or set AI_ENV_OPTIMIZER_DATA_DIR to an empty folder, then run ai-env-optimizer setup.",
          required: true, affects: ["ai-env-optimizer"]
        )]
      end
      if overlapping_data_folder?
        return [Finding.new(
          id: "product.config", category: "product", status: "warn",
          message: "The data folder is inside a folder that Claude, Codex, or Claude-Mem manages",
          detail: "Storage may not be measured or cleaned up while it is there, and that tool can change the folder.",
          remediation: "Set AI_ENV_OPTIMIZER_DATA_DIR to a folder outside ~/.claude, ~/.codex, and ~/.claude-mem, then run ai-env-optimizer setup.",
          required: true, affects: ["ai-env-optimizer"]
        )]
      end
      if StorageWalk.present?(config.path)
        config.load
        [Finding.new(
          id: "product.config", category: "product", status: "pass",
          message: "AI Environment Optimizer configuration is valid", required: true,
          affects: ["ai-env-optimizer"]
        )]
      else
        [Finding.new(
          id: "product.config", category: "product", status: "info",
          message: "AI Environment Optimizer has not been set up yet",
          remediation: "Run ai-env-optimizer setup when you want to save defaults.",
          required: false, affects: ["ai-env-optimizer"]
        )]
      end
    rescue ConfigError, OwnershipError, SystemCallError
      [Finding.new(
        id: "product.config", category: "product", status: "fail",
        message: "AI Environment Optimizer configuration is invalid",
        remediation: "Move the invalid file aside, then run ai-env-optimizer setup.",
        required: true, affects: ["ai-env-optimizer"]
      )]
    end

    def required?
      true
    end

    private

    def overlapping_data_folder?
      sources = StorageCatalog.new(home: @context.home, data_dir: @context.data_dir).sources.select(&:unclassified?)
      sources.any? do |source|
        "#{@context.data_dir}/".start_with?("#{source.resolve(home: @context.home, data_dir: @context.data_dir)}/")
      end
    rescue InternalError
      true
    end

    # The same conditions under which Config#claim refuses the folder.
    def data_folder_problem(config)
      return "is a symlink" if File.symlink?(config.data_dir)
      return "is not a folder" if File.exist?(config.data_dir) && !File.directory?(config.data_dir)

      config.verify_existing_ownership
      nil
    rescue OwnershipError
      "holds files but does not belong to AI Environment Optimizer"
    end
  end

  class WorkspaceCheck
    ID_PREFIXES = %w[workspaces.].freeze
    # A scan must not rewrite an index, start a monitor hook, or follow a caller's repository.
    GIT_STATUS_PREFIX = ["/usr/bin/git", "--no-optional-locks", "-c", "core.fsmonitor=false"].freeze
    # Git would run a submodule's own hooks and filters, so only its commit is compared.
    GIT_STATUS = ["status", "--porcelain", "--untracked-files=no", "--ignore-submodules=dirty"].freeze
    # Git can also be configured to write trace files, and a partial clone fetches missing
    # objects. GIT_ALLOW_PROTOCOL also stops that in versions without GIT_NO_LAZY_FETCH.
    GIT_ISOLATION = {
      "GIT_TRACE2" => "0", "GIT_TRACE2_EVENT" => "0", "GIT_TRACE2_PERF" => "0",
      "GIT_NO_LAZY_FETCH" => "1", "GIT_ALLOW_PROTOCOL" => "none"
    }.freeze

    def initialize(context)
      @context = context
    end

    def call
      unless StorageWalk.present?(@context.workspace_root)
        return [Finding.new(
          id: "workspaces.inventory", category: "workspaces", status: "warn",
          message: "Workspace root does not exist",
          remediation: "Run setup with an existing --workspace-root.", required: false
        )]
      end

      unopened = 0
      repos = Dir.children(@context.workspace_root).sort.each_with_object([]) do |entry, matches|
        candidate = File.join(@context.workspace_root, entry)
        next unless File.directory?(candidate)
        next unless StorageWalk.present?(File.join(candidate, ".git"))

        matches << candidate
      rescue SystemCallError
        unopened += 1
      end
      instructions = repos.count do |repo|
        ["AGENTS.md", "CLAUDE.md", ".claude/CLAUDE.md"].any? { |name| File.file?(File.join(repo, name)) }
      end
      results = repos.map { |repo| git_status(repo) }
      # Any output proves a change, so only an empty result has to be complete.
      checked = results.select { |result| result && result.success? && (!result.incomplete || !result.stdout.to_s.empty?) }
      unchecked = results.length - checked.length
      dirty = checked.count { |result| !result.stdout.to_s.empty? }
      noun = repos.length == 1 ? "workspace" : "workspaces"
      [Finding.new(
        id: "workspaces.inventory", category: "workspaces", status: unchecked.zero? && unopened.zero? ? "info" : "warn",
        message: "Workspace inventory inspected",
        detail: "#{repos.length} Git #{noun}; #{instructions} with agent instructions; #{dirty} with tracked changes" \
          "#{"; #{unchecked} could not be checked" if unchecked.positive?}" \
          "#{"; #{unopened} folders could not be opened" if unopened.positive?}",
        remediation: if unchecked.positive?
                       "Run git status in each workspace to find the ones that fail or take over 8 seconds. " \
                         "A workspace also stays unchecked when only files with a content filter, such as Git LFS, may have changed."
                     elsif unopened.positive?
                       "Restore access to the folders your user cannot open, or choose another --workspace-root."
                     elsif repos.empty?
                       "Only folders directly in the workspace root are checked. Pass --workspace-root PATH if your repositories are elsewhere."
                     end,
        required: false, affects: ["workspaces"]
      )]
    rescue SystemCallError
      [Finding.new(
        id: "workspaces.inventory", category: "workspaces", status: "unknown",
        message: "Workspace root is not readable",
        remediation: "Grant your terminal access to that folder in System Settings > Privacy & Security, " \
          "or choose another --workspace-root.",
        required: false
      )]
    end

    def required?
      false
    end

    private

    # Drops every Git setting of the calling shell, which could redirect or trace the command.
    # An invalid .git folder must not make Git report the repository above it.
    def git_environment(repo)
      parent = begin
        File.dirname(File.realpath(repo))
      rescue SystemCallError
        File.dirname(repo) # it was removed during the scan, so git itself will fail
      end
      ENV.keys.grep(/\AGIT_/).map { |name| [name, nil] }.to_h
         .merge(GIT_ISOLATION, "GIT_CEILING_DIRECTORIES" => parent)
    end

    # Returns nil, so the workspace counts as unchecked, unless every filter can be turned off
    # and a change is found without comparing files whose filter was needed.
    def git_status(repo)
      names = filter_names(repo)
      return nil unless names

      disabled = names.flat_map do |name|
        ["-c", "filter.#{name}.clean=", "-c", "filter.#{name}.process=", "-c", "filter.#{name}.required=false"]
      end
      command = GIT_STATUS_PREFIX + disabled + ["-C", repo] + GIT_STATUS
      result = @context.runner.run(command, timeout: 8, env: git_environment(repo))
      return result if names.empty? || !result.success? || result.stdout.to_s.empty?

      # Without its filter, an unchanged file can look changed.
      unfiltered = names.map { |name| ":(exclude,attr:filter=#{name})" }
      proven = @context.runner.run(command + ["--", "."] + unfiltered, timeout: 8, env: git_environment(repo))
      proven unless proven.success? && proven.stdout.to_s.empty?
    end

    # Content filters such as Git LFS store objects when git status runs them.
    def filter_names(repo)
      result = @context.runner.run(
        ["/usr/bin/git", "-C", repo, "config", "--name-only", "--get-regexp", "^filter\\..*\\.(clean|process)$"],
        timeout: 8, env: git_environment(repo)
      )
      return [] if result.status == 1 # no filter is configured
      # Output at the redaction limit may be cut short.
      return nil if !result.success? || result.incomplete || result.stdout.length >= Redactor::MAX_DETAIL_CHARACTERS

      names = result.stdout.each_line.map { |line| line.chomp[/\Afilter\.([\w.-]+)\.(?:clean|process)\z/, 1] }
      names.include?(nil) ? nil : names.uniq
    end
  end
end
