# frozen_string_literal: true

require_relative "test_helper"

class ChecksTest < Minitest::Test
  def test_doctor_is_useful_without_optional_tools
    in_tmpdir do |dir|
      context = AIOptimizer::CheckContext.new(
        home: dir,
        data_dir: File.join(dir, "data"),
        workspace_root: File.join(dir, "workspaces"),
        path: "",
        runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin",
        architecture: "arm64",
        macos_version: "15.6"
      )
      report = AIOptimizer::Doctor.new(context).run

      assert_equal 0, report.exit_code
      assert report.findings.any? { |finding| finding.id == "tools.claude.present" && finding.status == "warn" }
      assert report.findings.any? { |finding| finding.id == "tools.codex.present" && finding.status == "warn" }
      assert report.findings.any? { |finding| finding.id == "system.macos" && finding.status == "pass" }
    end
  end

  def test_mcp_details_never_expose_endpoints_or_tokens
    in_tmpdir do |dir|
      File.write(
        File.join(dir, ".claude.json"),
        JSON.generate("mcpServers" => { "private" => { "url" => "https://secret.example/mcp?token=abc123" } })
      )
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "x86_64", macos_version: "14.7"
      )
      output = AIOptimizer::Doctor.new(context).run.to_json

      refute_includes output, "secret.example"
      refute_includes output, "abc123"
      assert_includes output, "1 configured server"
    end
  end

  def test_broken_linked_skill_directory_is_reported_without_its_path
    in_tmpdir do |dir|
      skills_root = File.join(dir, ".codex", "skills")
      FileUtils.mkdir_p(skills_root)
      private_name = "confidential-missing-skill"
      File.symlink(File.join(dir, private_name), File.join(skills_root, private_name))
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      report = AIOptimizer::Doctor.new(context).run
      finding = report.findings.find { |item| item.id == "skills.linked_candidates" }

      assert_equal "warn", finding.status
      assert_includes finding.detail, "1 linked skill directory"
      refute_includes report.to_json, private_name
    end
  end

  def test_linked_skill_with_non_directory_path_component_does_not_hide_inventory
    in_tmpdir do |dir|
      skills_root = File.join(dir, ".codex", "skills")
      FileUtils.mkdir_p(File.join(skills_root, "valid"))
      File.write(File.join(skills_root, "valid", "SKILL.md"), "---\nname: valid\ndescription: Valid fixture\n---\n")
      plain_file = File.join(dir, "plain-file")
      File.write(plain_file, "not a directory")
      File.symlink(File.join(plain_file, "child"), File.join(skills_root, "unavailable"))
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      report = AIOptimizer::Doctor.new(context).run
      inventory = report.findings.find { |item| item.id == "skills.inventory" }
      linked = report.findings.find { |item| item.id == "skills.linked_candidates" }

      assert_includes inventory.detail, "1 skills"
      assert_equal "warn", linked.status
      refute report.findings.any? { |item| item.id == "checks.skills_check.unknown" }
    end
  end

  def test_linked_regular_file_is_not_counted_as_a_skill_directory
    in_tmpdir do |dir|
      skills_root = File.join(dir, ".codex", "skills")
      FileUtils.mkdir_p(skills_root)
      regular_file = File.join(dir, "not-a-skill-directory")
      File.write(regular_file, "fixture")
      File.symlink(regular_file, File.join(skills_root, "linked-file"))
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      finding = AIOptimizer::Doctor.new(context).run.findings.find do |item|
        item.id == "skills.linked_candidates"
      end

      assert_equal "warn", finding.status
      assert_includes finding.detail, "could not be used"
    end
  end

  def test_available_linked_skill_directory_remains_a_valid_skill
    in_tmpdir do |dir|
      source = File.join(dir, "shared", "valid-skill")
      skills_root = File.join(dir, ".codex", "skills")
      FileUtils.mkdir_p(source)
      FileUtils.mkdir_p(skills_root)
      File.write(File.join(source, "SKILL.md"), "---\nname: valid-skill\ndescription: Valid fixture\n---\n")
      File.symlink(source, File.join(skills_root, "valid-skill"))
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      report = AIOptimizer::Doctor.new(context).run
      inventory = report.findings.find { |item| item.id == "skills.inventory" }

      assert_includes inventory.detail, "1 skills"
      refute report.findings.any? { |item| item.id == "skills.linked_candidates" }
    end
  end

  def test_workspace_scan_reports_counts_not_names
    in_tmpdir do |dir|
      root = File.join(dir, "workspaces")
      private_name = "confidential-customer"
      repo = File.join(root, private_name)
      FileUtils.mkdir_p(File.join(repo, ".git"))
      File.write(File.join(repo, "AGENTS.md"), "instructions")
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: root,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )
      output = AIOptimizer::Scanner.new(context).run.to_json

      refute_includes output, private_name
      assert_includes output, "1 Git workspace"
    end
  end

  def test_agentation_atk_launch_agent_alone_is_informational
    in_tmpdir do |dir|
      launch_agents = File.join(dir, "Library", "LaunchAgents")
      FileUtils.mkdir_p(launch_agents)
      File.write(File.join(launch_agents, "com.agentation.mcp-server.plist"), "fixture")
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      finding = AIOptimizer::Doctor.new(context).run.findings.find { |item| item.id == "tools.atk.present" }
      assert_equal "info", finding.status
      assert_includes finding.message, "Agentation"
    end
  end

  def test_claude_mem_plugin_counts_as_installed
    in_tmpdir do |dir|
      plugin = File.join(dir, ".codex", "plugins", "cache", "claude-mem-local", "claude-mem", "13.15.3")
      FileUtils.mkdir_p(File.join(plugin, "scripts"))
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      finding = AIOptimizer::Doctor.new(context).run.findings.find { |item| item.id == "tools.claude_mem.present" }
      assert_equal "pass", finding.status
      assert_includes finding.detail, "plugin"
    end
  end

  def test_path_aliases_to_same_executable_are_not_duplicates
    in_tmpdir do |dir|
      first = File.join(dir, "first")
      second = File.join(dir, "second")
      FileUtils.mkdir_p([first, second])
      executable = File.join(first, "codex")
      File.write(executable, "fixture")
      File.chmod(0o755, executable)
      File.symlink(executable, File.join(second, "codex"))
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: [first, second].join(File::PATH_SEPARATOR),
        runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      finding = AIOptimizer::Doctor.new(context).run.findings.find { |item| item.id == "tools.codex.present" }
      assert_equal "pass", finding.status
      refute_includes finding.detail, "PATH matches"
    end
  end

  def test_distinct_path_matches_use_non_destructive_remediation
    in_tmpdir do |dir|
      first = File.join(dir, "first")
      second = File.join(dir, "second")
      FileUtils.mkdir_p([first, second])
      [first, second].each do |root|
        executable = File.join(root, "codex")
        File.write(executable, "fixture")
        File.chmod(0o755, executable)
      end
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: [first, second].join(File::PATH_SEPARATOR),
        runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      finding = AIOptimizer::Doctor.new(context).run.findings.find { |item| item.id == "tools.codex.present" }
      assert_equal "warn", finding.status
      assert_includes finding.remediation, "preferred codex"
      refute_includes finding.remediation, "Remove stale PATH entries"
    end
  end

  def test_skill_names_shared_across_tool_roots_are_informational
    in_tmpdir do |dir|
      [".claude", ".codex"].each do |tool_root|
        skill = File.join(dir, tool_root, "skills", "shared-skill")
        FileUtils.mkdir_p(skill)
        File.write(File.join(skill, "SKILL.md"), "---\nname: shared-skill\ndescription: fixture\n---\n")
      end
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      finding = AIOptimizer::Doctor.new(context).run.findings.find { |item| item.id == "skills.inventory" }
      assert_equal "info", finding.status
      assert_includes finding.detail, "shared across tool roots"
      assert_nil finding.remediation
    end
  end

  def test_invalid_skill_frontmatter_still_warns
    in_tmpdir do |dir|
      skill = File.join(dir, ".codex", "skills", "invalid")
      FileUtils.mkdir_p(skill)
      File.write(File.join(skill, "SKILL.md"), "missing frontmatter")
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
        path: "", runner: TestSupport::FakeCommandRunner.new,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      finding = AIOptimizer::Doctor.new(context).run.findings.find { |item| item.id == "skills.inventory" }
      assert_equal "warn", finding.status
      assert_includes finding.remediation, "frontmatter"
    end
  end

  def finding_for(dir, id, path: "", runner: TestSupport::FakeCommandRunner.new, engine: AIOptimizer::Doctor)
    engine.new(context_for(dir, path: path, runner: runner)).run.findings.find { |item| item.id == id }
  end

  def context_for(dir, path: "", runner: TestSupport::FakeCommandRunner.new)
    AIOptimizer::CheckContext.new(
      home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
      path: path, runner: runner,
      platform: "darwin", architecture: "arm64", macos_version: "15.6"
    )
  end

  def write_skill(dir, tool_root, name, description)
    skill = File.join(dir, tool_root, "skills", name)
    FileUtils.mkdir_p(skill)
    File.write(File.join(skill, "SKILL.md"), "---\nname: #{name}\ndescription: #{description}\n---\n")
    skill
  end

  def test_codex_mcp_count_ignores_nested_tables
    in_tmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".codex"))
      File.write(File.join(dir, ".codex", "config.toml"), <<~TOML)
        [mcp_servers.alpha] # trailing comment
        command = "a"
        [mcp_servers.alpha.env]
        KEY = "value"
        [mcp_servers.alpha.tools.run]
        approval_mode = "approve"
        [mcp_servers."dotted.name"]
        command = "b"
        [mcp_servers.only_nested.env]
        KEY = "value"
        [mcp_servers_unrelated.gamma]
      TOML

      assert_includes finding_for(dir, "mcp.codex.configured").detail, "3 configured servers"
    end
  end

  def test_claude_mcp_count_is_split_by_scope
    in_tmpdir do |dir|
      servers = { "one" => {}, "two" => {} }
      File.write(File.join(dir, ".claude.json"), JSON.generate(
        "mcpServers" => servers,
        "projects" => {
          "/private/a" => { "mcpServers" => { "three" => {} } },
          "/private/b" => { "mcpServers" => {} },
          "/private/c" => nil
        },
        "unrelatedCache" => { "mcpServers" => servers }
      ))
      FileUtils.mkdir_p(File.join(dir, ".claude"))
      File.write(File.join(dir, ".claude", "settings.json"), JSON.generate("mcpServers" => { "four" => {} }))

      detail = finding_for(dir, "mcp.claude.configured").detail
      assert_includes detail, "4 configured servers (2 user, 1 local across 1 project, 0 in distinct project .mcp.json files, 1 in settings.json; a name used in several scopes is counted in each)"
      refute_includes detail, "/private"
    end
  end

  def test_only_shared_skills_with_different_content_are_reported
    in_tmpdir do |dir|
      source = write_skill(dir, ".agents", "linked", "same")
      FileUtils.mkdir_p(File.join(dir, ".claude", "skills"))
      File.symlink(source, File.join(dir, ".claude", "skills", "linked"))
      [".claude", ".codex"].each { |root| write_skill(dir, root, "copied", "same") }

      inventory = finding_for(dir, "skills.inventory")
      assert_equal "info", inventory.status
      assert_includes inventory.detail, "1 linked to one file, 1 with matching SKILL.md, 0 with different SKILL.md"
      assert_nil finding_for(dir, "skills.divergent_copies")

      [".claude", ".codex"].each { |root| write_skill(dir, root, "private-drift", root) }
      divergent = finding_for(dir, "skills.divergent_copies")
      assert_equal "info", divergent.status
      assert_includes divergent.detail, "1 shared skill name"
      refute_includes divergent.to_h.to_s, "private-drift"
    end
  end

  def test_failed_git_status_is_not_reported_as_clean
    in_tmpdir do |dir|
      repo = File.join(dir, "private-repo")
      FileUtils.mkdir_p(File.join(repo, ".git"))
      command = "/usr/bin/git --no-optional-locks -c core.fsmonitor=false -C #{repo} status --porcelain --untracked-files=no --ignore-submodules=dirty"
      runner = TestSupport::FakeCommandRunner.new(command => { stdout: "", stderr: "", status: 124, timed_out: true })

      finding = finding_for(dir, "workspaces.inventory", runner: runner, engine: AIOptimizer::Scanner)
      assert_equal "warn", finding.status
      assert_includes finding.detail, "1 could not be checked"
      refute_includes finding.to_h.to_s, "private-repo"
    end
  end

  def test_failed_version_command_warns
    in_tmpdir do |dir|
      executable = File.join(dir, "codex")
      File.write(executable, "fixture")
      File.chmod(0o755, executable)
      runner = TestSupport::FakeCommandRunner.new("#{executable} --version" => { stdout: "", stderr: "", status: 1 })

      finding = finding_for(dir, "tools.codex.present", path: dir, runner: runner)
      assert_equal "warn", finding.status
      assert_includes finding.message, "version check failed"
      assert_includes finding.remediation, "codex --version"
    end
  end

  def test_claude_configuration_that_is_not_an_object_is_a_parse_warning
    in_tmpdir do |dir|
      File.write(File.join(dir, ".claude.json"), "[]")

      assert_equal "warn", finding_for(dir, "mcp.claude.parse").status
      assert finding_for(dir, "mcp.codex.configured")
    end
  end

  def test_codex_configuration_is_read_as_utf8_in_any_locale
    in_tmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".codex"))
      File.write(File.join(dir, ".codex", "config.toml"), "# caf\u00e9\n[mcp_servers.alpha]\n")
      cli = File.expand_path("../bin/ai-env-optimizer", __dir__)
      environment = { "HOME" => dir, "LC_ALL" => "C", "PATH" => "/usr/bin:/bin" }
      output, = Open3.capture2(environment, cli, "doctor", "--json")

      assert_includes output, "mcp.codex.configured"
    end
  end

  def codex_servers(text)
    AIOptimizer::CodexConfig.mcp_servers(text)
  end

  def test_codex_servers_are_found_in_every_table_form
    assert_equal 1, codex_servers("[ mcp_servers . alpha ]\n")
    assert_equal 2, codex_servers("[mcp_servers]\nalpha = { command = \"a\" }\nbeta.command = \"b\"\n")
    assert_equal 1, codex_servers("mcp_servers.alpha.command = \"a\"\n")
    assert_equal 1, codex_servers("[mcp_servers.\"a]b\"]\n")
    assert_equal 2, codex_servers("mcp_servers = { alpha = { command = \"a\", args = [{ x = 1 }] }, beta = {} }\n")
  end

  def test_codex_headers_inside_values_are_not_servers
    assert_equal 1, codex_servers("notes = '''\n[mcp_servers.fake]\n'''\n[mcp_servers.real]\n")
    assert_equal 1, codex_servers("args = [\n  [\"mcp_servers.fake\"],\n  \"]\", # ]\n]\n[mcp_servers.real]\n")
  end

  def test_malformed_codex_configuration_is_a_parse_warning_for_codex_only
    ["mcp_servers.alpha = 1\n", "[mcp_servers.alpha]\ncommand =\n", "[[mcp_servers.alpha]]\n", "[mcp_servers.alpha\n", "notes = \"\"\"\nnever closed\n", "args = [\n", "not toml\n"].each do |text|
      assert_raises(AIOptimizer::ConfigError, text) { codex_servers(text) }
    end
    in_tmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".codex"))
      File.write(File.join(dir, ".codex", "config.toml"), "[mcp_servers.alpha\n")
      assert_equal "warn", finding_for(dir, "mcp.codex.parse").status
      assert_equal "info", finding_for(dir, "mcp.claude.configured").status
    end
  end

  def test_project_mcp_json_servers_are_counted_for_recorded_projects
    in_tmpdir do |dir|
      projects = %w[private-one private-two private-three].map { |name| File.join(dir, name) }
      FileUtils.mkdir_p(projects)
      File.write(File.join(projects[0], ".mcp.json"), JSON.generate("mcpServers" => { "a" => {}, "b" => {} }))
      File.write(File.join(projects[1], ".mcp.json"), "{broken")
      File.write(File.join(projects[2], ".mcp.json"), JSON.generate("mcpServers" => { "unrecorded" => {} }))
      File.write(File.join(dir, ".claude.json"), JSON.generate(
        "projects" => { projects[0] => {}, projects[1] => {}, File.join(dir, "gone") => {} }
      ))

      finding = finding_for(dir, "mcp.claude.configured")
      assert_equal "warn", finding.status
      assert_includes finding.detail, "2 configured servers (0 user, 0 local across 0 projects, 2 in distinct project .mcp.json files"
      assert_includes finding.detail, "1 project .mcp.json file could not be read"
      refute_includes finding.to_h.to_s, "private-"
    end
  end

  def test_malformed_mcp_server_definitions_are_parse_warnings
    [{ "mcpServers" => [] }, { "mcpServers" => nil }, { "mcpServers" => { "one" => nil } }, { "projects" => [] }].each do |config|
      in_tmpdir do |dir|
        File.write(File.join(dir, ".claude.json"), JSON.generate(config))
        finding = finding_for(dir, "mcp.claude.parse")
        assert_equal "warn", finding.status
        assert_includes finding.detail, "~/.claude.json is present but invalid"
      end
    end
  end

  def test_unreadable_provider_configuration_does_not_hide_the_other_provider
    in_tmpdir do |dir|
      path = File.join(dir, ".claude.json")
      File.write(path, "{}")
      File.chmod(0, path)

      assert_equal "warn", finding_for(dir, "mcp.claude.parse").status
      assert_equal "info", finding_for(dir, "mcp.codex.configured").status
    end
  end

  def test_workspace_scan_does_not_rewrite_the_git_index
    in_tmpdir do |dir|
      repo = File.join(dir, "repo")
      git = ["/usr/bin/git", "-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid"]
      assert system("/usr/bin/git", "init", "-q", repo)
      File.write(File.join(repo, "tracked"), "same")
      assert system(*git, "add", "tracked")
      assert system(*git, "commit", "-q", "-m", "fixture")
      File.utime(Time.now + 60, Time.now + 60, File.join(repo, "tracked"))
      index = File.join(repo, ".git", "index")
      before = File.binread(index)

      finding = finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner)
      assert_includes finding.detail, "1 Git workspace; 0 with agent instructions; 0 with tracked changes"
      assert_equal before, File.binread(index)
    end
  end

  def test_version_output_other_than_a_number_is_not_reported
    unavailable = "version unavailable, so known faults were not looked for"
    in_tmpdir do |dir|
      executable = File.join(dir, "codex")
      File.write(executable, "fixture")
      File.chmod(0o755, executable)
      { "codex-cli 1.2.3 (/private/customer)" => "1.2.3", "loaded /private/customer" => unavailable,
        "Node 22.1.0" => unavailable, "account 1234.5678.90" => unavailable,
        "codex account 1234.5678.90\ncodex-cli 1.2.3" => "1.2.3", "codex wrapper using Node 22.1.0, codex-cli 1.2.3" => unavailable,
        "codex 1.2.3-nightly" => "1.2.3-nightly", "codex 1.2.3\n" => "1.2.3", "codex-cli 1.2.3+private.1" => "1.2.3" }.each do |output, detail|
        runner = TestSupport::FakeCommandRunner.new("#{executable} --version" => { stdout: output, stderr: "", status: 0 })
        assert_equal detail, finding_for(dir, "tools.codex.present", path: dir, runner: runner).detail
      end
    end
  end

  def test_unknown_macos_version_is_unknown_not_unsupported
    in_tmpdir do |dir|
      context = lambda do |version|
        AIOptimizer::CheckContext.new(
          home: dir, data_dir: dir, workspace_root: dir, path: "", runner: nil,
          platform: "darwin", architecture: "arm64", macos_version: version
        )
      end
      statuses = ["", "12.7", "13.0"].map { |version| AIOptimizer::SystemCheck.new(context.call(version)).call.first.status }
      assert_equal %w[unknown fail pass], statuses
    end
  end

  def test_unreadable_skill_copy_is_not_called_different
    in_tmpdir do |dir|
      [".claude", ".codex"].each { |root| write_skill(dir, root, "copied", root) }
      File.chmod(0, File.join(dir, ".codex", "skills", "copied", "SKILL.md"))

      assert_includes finding_for(dir, "skills.inventory").detail, "0 with different SKILL.md, 1 not comparable), 0 invalid frontmatter files, 1 unreadable files"
      assert_nil finding_for(dir, "skills.divergent_copies")
    end
  end

  def test_frontmatter_accepts_crlf_and_folded_values_but_not_blank_names
    { "---\r\nname: ok\r\ndescription: ok\r\n---\r\n" => "0 invalid",
      "---\nname: ok\ndescription:\n  folded\n---\n" => "0 invalid",
      "\uFEFF---\nname: ok\ndescription: ok\n---\n" => "0 invalid",
      "---\nname:\ndescription: ok\n---\n" => "1 invalid",
      "---\nname: \"\"\ndescription: ok\n---\n" => "1 invalid",
      "---\nname: ok\ndescription: # later\n---\n" => "1 invalid" }.each do |content, expected|
      in_tmpdir do |dir|
        File.binwrite(File.join(write_skill(dir, ".codex", "fixture", "x"), "SKILL.md"), content)
        assert_includes finding_for(dir, "skills.inventory").detail, expected
      end
    end
  end

  def test_unreadable_workspace_root_is_unknown_with_a_next_step
    in_tmpdir do |dir|
      root = File.join(dir, "root")
      FileUtils.mkdir_p(root)
      File.chmod(0, root)
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: dir, workspace_root: root, path: "", runner: nil,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )

      finding = AIOptimizer::WorkspaceCheck.new(context).call.first
      assert_equal "unknown", finding.status
      refute_nil finding.remediation
    ensure
      File.chmod(0o700, root)
    end
  end

  def test_codex_keys_and_quotes_follow_toml_rules
    assert_equal 1, codex_servers("[mcp_servers.alpha]\n[mcp_servers.\"\\u0061lpha\".env]\n")
    assert_equal 2, codex_servers("a = '\"\"\"'\n[mcp_servers.one]\nb = 1 # \"\"\"\n[mcp_servers.two]\n")
    assert_equal 1, codex_servers("when = 2026-01-02 03:04:05Z\r\nn = -1.5e3\r\n[mcp_servers.one]\r\n")
  end

  def test_linked_configuration_is_followed_and_a_broken_link_is_not_zero
    in_tmpdir do |dir|
      FileUtils.mkdir_p([File.join(dir, "dotfiles"), File.join(dir, ".codex")])
      File.write(File.join(dir, "dotfiles", "config.toml"), "[mcp_servers.alpha]\n")
      File.symlink(File.join(dir, "dotfiles", "config.toml"), File.join(dir, ".codex", "config.toml"))
      File.symlink(File.join(dir, "private-missing"), File.join(dir, ".claude.json"))

      assert_includes finding_for(dir, "mcp.codex.configured").detail, "1 configured server"
      broken = finding_for(dir, "mcp.claude.parse")
      assert_equal "warn", broken.status
      refute_includes broken.to_h.to_s, "private-missing"
    end
  end

  def test_unreachable_recorded_project_is_reported_as_incomplete
    in_tmpdir do |dir|
      project = File.join(dir, "project")
      FileUtils.mkdir_p(project)
      File.write(File.join(project, ".mcp.json"), JSON.generate("mcpServers" => { "a" => {} }))
      File.write(File.join(dir, ".claude.json"), JSON.generate("projects" => { project => {} }))
      File.chmod(0, project)

      finding = finding_for(dir, "mcp.claude.configured")
      assert_equal "warn", finding.status
      assert_includes finding.detail, "1 project .mcp.json file could not be read"
    ensure
      File.chmod(0o700, project)
    end
  end

  def test_workspace_scan_ignores_monitor_hooks_and_the_callers_repository
    in_tmpdir do |dir|
      %w[clean dirty].each { |name| assert system("/usr/bin/git", "init", "-q", File.join(dir, name)) }
      File.write(File.join(dir, "dirty", "file"), "x")
      assert system("/usr/bin/git", "-C", File.join(dir, "dirty"), "add", "file")
      hook = File.join(dir, "hook")
      File.write(hook, "#!/bin/sh\ntouch '#{dir}/hook-ran'\n")
      File.chmod(0o755, hook)
      assert system("/usr/bin/git", "-C", File.join(dir, "clean"), "config", "core.fsmonitor", hook)
      ENV["GIT_DIR"] = File.join(dir, "dirty", ".git")

      finding = finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner)
      assert_includes finding.detail, "2 Git workspaces; 0 with agent instructions; 1 with tracked changes"
      refute File.exist?(File.join(dir, "hook-ran"))
    ensure
      ENV.delete("GIT_DIR")
    end
  end

  def test_empty_claude_mem_cache_directory_is_not_an_installation
    in_tmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".claude", "plugins", "cache", "vendor", "claude-mem", "1.0.0"))
      assert_equal "info", finding_for(dir, "tools.claude_mem.present").status
    end
  end

  def test_invalid_toml_values_and_repeated_tables_are_not_counted
    ["[mcp_servers.a]\nstartup_timeout_sec = 1abc\n", "[mcp_servers.a]\n[mcp_servers.a]\n",
     "\"\\U00110000\" = 1\n", "a = #{"[" * 5_000}#{"]" * 5_000}\n"].each do |text|
      assert_raises(AIOptimizer::ConfigError, text[0, 40]) { codex_servers(text) }
    end
    assert_equal 1, codex_servers("a = [0x1F, 0b1, +1_000.5e-3, inf, 07:32:00, true]\n[[b]]\n[b.c]\n[[b]]\n[b.c]\n[mcp_servers.a]\n")
  end

  def test_folders_that_cannot_be_opened_are_reported_not_skipped
    in_tmpdir do |dir|
      locked = [File.join(dir, "locked"), File.join(dir, ".codex", "skills", "locked")]
      FileUtils.mkdir_p(locked)
      File.chmod(0, *locked)

      workspaces = finding_for(dir, "workspaces.inventory", engine: AIOptimizer::Scanner)
      assert_equal "warn", workspaces.status
      assert_includes workspaces.detail, "1 folders could not be opened"
      skills = finding_for(dir, "skills.inventory")
      assert_equal "warn", skills.status
      assert_includes skills.detail, "1 unreadable files"
    ensure
      File.chmod(0o700, *locked)
    end
  end

  def test_bundled_codex_skills_are_counted
    in_tmpdir do |dir|
      write_skill(dir, ".codex", ".system/bundled", "x")
      assert_includes finding_for(dir, "skills.inventory").detail, "1 skills"
    end
  end

  def test_number_inside_a_path_is_not_the_version
    in_tmpdir do |dir|
      executable = File.join(dir, "codex")
      File.write(executable, "fixture")
      File.chmod(0o755, executable)
      runner = TestSupport::FakeCommandRunner.new("#{executable} --version" => { stdout: "using /opt/2026.10/bin\ncodex 1.2.3\n", stderr: "", status: 0 })
      assert_equal "1.2.3", finding_for(dir, "tools.codex.present", path: dir, runner: runner).detail
    end
  end

  def test_repeated_toml_keys_are_not_counted
    ["[mcp_servers.a]\ncommand = 1\ncommand = 2\n", "mcp_servers = { a = {} }\n[mcp_servers]\n",
     "mcp_servers = { a = {} }\n[mcp_servers.b]\n", "mcp_servers = { a = {}, a = {} }\n",
     "[mcp_servers.a]\nenv = {}\nenv.b = 1\n", "[mcp_servers.a]\ntimeout = 01\n",
     "[mcp_servers.a]\nenv.b = 1\n[mcp_servers.a.env]\n", "[mcp_servers.a]\ncommand = \"\\q\"\n"].each do |text|
      assert_raises(AIOptimizer::ConfigError, text) { codex_servers(text) }
    end
    assert_equal 0, codex_servers("a = [{ x = 1 }, { x = 2 }]\n")
    assert_equal 1, codex_servers("t = 1\n\"\\t\" = \"tab \\t, quote \\\", \\u00e9\"\nlong = \"\"\"a \\\n  b\"\"\"\n[mcp_servers.a]\n")
  end

  def test_empty_broken_and_unlistable_skills_do_not_hide_the_others
    in_tmpdir do |dir|
      write_skill(dir, ".claude", "good", "x")
      File.write(File.join(write_skill(dir, ".claude", "empty", "x"), "SKILL.md"), "")
      broken = File.join(write_skill(dir, ".claude", "broken", "x"), "SKILL.md")
      File.delete(broken)
      File.symlink(File.join(dir, "missing"), broken)
      FileUtils.mkdir_p([File.join(dir, ".codex"), File.join(dir, ".agents", "skills")])
      File.symlink(File.join(dir, "missing"), File.join(dir, ".codex", "skills"))
      File.chmod(0, File.join(dir, ".agents", "skills"))

      finding = finding_for(dir, "skills.inventory")
      assert_equal "warn", finding.status
      assert_includes finding.detail, "3 skills"
      # The broken file, the broken root link, and the locked root.
      assert_includes finding.detail, "1 invalid frontmatter files, 3 unreadable files or folders"
    ensure
      File.chmod(0o700, File.join(dir, ".agents", "skills"))
    end
  end

  def test_bundled_and_personal_codex_skills_are_one_tool
    in_tmpdir do |dir|
      write_skill(dir, ".codex", "same", "one")
      write_skill(dir, ".codex", ".system/same", "two")
      assert_includes finding_for(dir, "skills.inventory").detail, "2 skills, 0 names shared across tool roots"
      assert_nil finding_for(dir, "skills.divergent_copies")
    end
  end

  def test_version_comes_from_the_line_that_names_the_tool
    in_tmpdir do |dir|
      executable = File.join(dir, "codex")
      File.write(executable, "fixture")
      File.chmod(0o755, executable)
      runner = TestSupport::FakeCommandRunner.new("#{executable} --version" => { stdout: "Node 22.1.0\ncodex-cli 1.2.3\n", stderr: "", status: 0 })
      assert_equal "1.2.3", finding_for(dir, "tools.codex.present", path: dir, runner: runner).detail
    end
  end

  def test_workspace_scan_does_not_run_content_filters
    in_tmpdir do |dir|
      repo = File.join(dir, "repo")
      git = ["/usr/bin/git", "-C", repo]
      assert system("/usr/bin/git", "init", "-q", repo)
      File.write(File.join(repo, ".gitattributes"), "file filter=probe\n")
      File.write(File.join(repo, "file"), "one")
      assert system(*git, "add", ".")
      assert system(*git, "config", "filter.probe.clean", "touch '#{dir}/filter-ran'; cat")
      assert system(*git, "config", "filter.probe.required", "true")
      File.write(File.join(repo, "file"), "two")
      File.utime(Time.now + 60, Time.now + 60, File.join(repo, "file"))

      finding = finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner)
      assert_includes finding.detail, "1 with tracked changes"
      refute_includes finding.detail, "could not be checked"
      refute File.exist?(File.join(dir, "filter-ran"))
    end
  end

  def test_a_third_unreadable_copy_does_not_hide_a_proven_difference
    in_tmpdir do |dir|
      [".claude", ".codex", ".agents"].each { |root| write_skill(dir, root, "copied", root) }
      File.chmod(0, File.join(dir, ".agents", "skills", "copied", "SKILL.md"))

      assert_includes finding_for(dir, "skills.inventory").detail, "1 with different SKILL.md, 0 not comparable"
      assert finding_for(dir, "skills.divergent_copies")
    end
  end

  def test_a_named_pipe_in_place_of_a_file_does_not_block_the_check
    in_tmpdir do |dir|
      [".claude", ".codex"].each do |root|
        path = File.join(write_skill(dir, root, "pipe", "x"), "SKILL.md")
        File.delete(path)
        File.mkfifo(path)
      end
      Timeout.timeout(5) { assert_includes finding_for(dir, "skills.inventory").detail, "2 unreadable files" }
    end
  end

  # Restoring access must not make a known difference look resolved and then new.
  def test_skill_problems_that_could_not_be_compared_are_marked_unchecked
    both = %w[skills.divergent_copies skills.linked_candidates]
    {
      ->(copy) { File.chmod(0, File.join(copy, "SKILL.md")) } => both.first(1),
      ->(copy) { File.chmod(0, copy) } => both.first(1),
      ->(copy) { File.rename(copy, "#{copy}-moved"); File.symlink("#{copy}-none", copy) } => both.first(1),
      ->(copy) { File.chmod(0, File.dirname(copy)) } => both,
      ->(copy) { File.write(File.join(copy, "SKILL.md"), "no header") } => [],
      ->(copy) { File.chmod(0, File.join(File.dirname(copy), "other", "SKILL.md")) } => []
    }.each do |damage, expected|
      in_tmpdir do |dir|
        write_skill(dir, ".claude", "shared", "same")
        copy = write_skill(dir, ".codex", "shared", "same")
        write_skill(dir, ".codex", "other", "alone")
        assert_empty finding_for(dir, "skills.inventory").unchecked
        damage.call(copy)
        begin
          assert_equal expected, finding_for(dir, "skills.inventory").unchecked
        ensure
          File.chmod(0o755, File.dirname(copy))
          File.chmod(0o755, copy) if File.directory?(copy)
        end
      end
    end
  end

  def test_an_unreadable_configuration_marks_its_inventory_unchecked
    in_tmpdir do |dir|
      FileUtils.mkdir_p([File.join(dir, ".codex"), File.join(dir, "Library", "Application Support", "Claude")])
      [".claude.json", ".codex/config.toml", "Library/Application Support/Claude/claude_desktop_config.json"].each do |name|
        File.write(File.join(dir, name), "[ broken")
      end
      %w[claude codex claude_desktop].each do |name|
        assert_equal ["mcp.#{name}.configured"], finding_for(dir, "mcp.#{name}.parse").unchecked
      end
    end
  end

  def test_a_crashed_check_marks_only_its_own_findings_unchecked
    in_tmpdir do |dir|
      crashed = Struct.new(:required?) do
        def call
          raise "private"
        end
      end
      scan = -> { AIOptimizer::Scanner.new(context_for(dir)).run.findings }
      healthy = scan.call.map(&:id)
      AIOptimizer::Scanner::CHECKS.each do |check|
        check.stub(:new, ->(_context) { crashed.new(false) }) do
          findings = scan.call
          crash = findings.find { |finding| finding.id.start_with?("checks.") }
          assert_equal healthy - findings.map(&:id), healthy.select { |id| id.start_with?(*crash.unchecked) }
          refute_includes crash.to_h.keys, :unchecked
        end
      end
    end
  end

  def test_a_data_folder_that_cannot_be_claimed_is_not_reported_as_valid_or_never_set_up
    {
      ->(data) { FileUtils.mkdir_p(data); File.write(File.join(data, "notes.txt"), "x") } => "does not belong to",
      ->(data) { File.write(data, "x") } => "is not a folder",
      ->(data) { AIOptimizer::Config.new(data_dir: "#{data}-real").claim; File.symlink("#{data}-real", data) } => "is a symlink"
    }.each do |damage, message|
      in_tmpdir do |dir|
        damage.call(File.join(dir, "data"))
        assert_raises(AIOptimizer::OwnershipError) { AIOptimizer::Config.new(data_dir: File.join(dir, "data")).claim }
        finding = finding_for(dir, "product.config")
        assert_equal "fail", finding.status
        assert_includes finding.message, message
        refute_includes finding.remediation, "invalid file"
      end
    end
  end

  def test_a_link_to_a_missing_product_configuration_is_invalid_not_absent
    in_tmpdir do |dir|
      AIOptimizer::Config.new(data_dir: File.join(dir, "data")).claim
      File.symlink(File.join(dir, "missing"), File.join(dir, "data", "config.json"))
      assert_equal "fail", finding_for(dir, "product.config").status
    end
  end

  def test_instructions_in_the_claude_folder_are_counted
    in_tmpdir do |dir|
      FileUtils.mkdir_p([File.join(dir, "repo", ".git"), File.join(dir, "repo", ".claude")])
      File.write(File.join(dir, "repo", ".claude", "CLAUDE.md"), "x")
      assert_includes finding_for(dir, "workspaces.inventory", engine: AIOptimizer::Scanner).detail, "1 with agent instructions"
    end
  end

  def test_workspace_is_unchecked_when_its_filters_cannot_be_turned_off
    lookup = "config --name-only --get-regexp ^filter\\..*\\.(clean|process)$"
    [{ status: 128, stdout: "" }, { status: 124, stdout: "", timed_out: true },
     { status: 0, stdout: "filter.odd name.clean\n" }, { status: 0, stdout: "filter.a.clean\n", incomplete: true }].each do |result|
      in_tmpdir do |dir|
        repo = File.join(dir, "repo")
        FileUtils.mkdir_p(File.join(repo, ".git"))
        runner = TestSupport::FakeCommandRunner.new("/usr/bin/git -C #{repo} #{lookup}" => { stderr: "" }.merge(result))

        assert_includes finding_for(dir, "workspaces.inventory", runner: runner, engine: AIOptimizer::Scanner).detail, "1 could not be checked"
        refute(runner.calls.any? { |call| call.fetch(:argv).include?("--porcelain") })
      end
    end
  end

  def test_filters_are_found_when_the_caller_redirects_git_config
    in_tmpdir do |dir|
      repo = filtered_repository(File.join(dir, "repo"), "touch '#{dir}/filter-ran'; cat")
      File.write(File.join(dir, "other-config"), "")
      ENV["GIT_CONFIG"] = File.join(dir, "other-config")
      finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner)
      refute File.exist?(File.join(dir, "filter-ran")), repo
    ensure
      ENV.delete("GIT_CONFIG")
    end
  end

  def test_filters_configured_inside_a_submodule_do_not_run
    in_tmpdir do |dir|
      source = filtered_repository(File.join(dir, "source"), "cat", workspace: false)
      repo = File.join(dir, "repo")
      git = ["/usr/bin/git", "-C", repo, "-c", "protocol.file.allow=always", "-c", "user.name=Test", "-c", "user.email=test@example.invalid"]
      assert system("/usr/bin/git", "init", "-q", repo)
      assert system(*git, "submodule", "--quiet", "add", source, "module", err: File::NULL)
      assert system(*git, "commit", "-q", "-m", "fixture")
      assert system("/usr/bin/git", "-C", File.join(repo, "module"), "config", "filter.probe.clean", "touch '#{dir}/filter-ran'; cat")
      File.write(File.join(repo, "module", "file"), "two")
      FileUtils.rm_rf(source)

      finding = finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner)
      assert_includes finding.detail, "1 Git workspace; 0 with agent instructions; 0 with tracked changes"
      refute File.exist?(File.join(dir, "filter-ran"))
    end
  end

  # A repository with one committed file that has a content filter and a changed timestamp.
  def filtered_repository(repo, filter, workspace: true)
    git = ["/usr/bin/git", "-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid"]
    assert system("/usr/bin/git", "init", "-q", repo)
    File.write(File.join(repo, ".gitattributes"), "file filter=probe\n")
    File.write(File.join(repo, "file"), "one")
    assert system(*git, "add", ".")
    assert system(*git, "commit", "-q", "-m", "fixture")
    assert system(*git, "config", "filter.probe.clean", filter)
    File.write(File.join(repo, "file"), "two") if workspace
    repo
  end

  def test_claude_skills_may_leave_out_their_name
    in_tmpdir do |dir|
      [".claude", ".codex"].each do |root|
        File.write(File.join(write_skill(dir, root, "unnamed", "x"), "SKILL.md"), "---\ndescription: works\n---\n")
      end
      assert_includes finding_for(dir, "skills.inventory").detail, "1 invalid frontmatter files" # Codex needs one

      ["Only instructions.\n", "---\nname: x\n---\nBody\n"].each do |content|
        File.write(File.join(dir, ".claude", "skills", "unnamed", "SKILL.md"), content)
        assert_includes finding_for(dir, "skills.inventory").detail, "1 invalid frontmatter files"
      end
    end
  end

  def test_project_file_shared_through_a_hard_link_is_counted_once
    in_tmpdir do |dir|
      projects = %w[one two].map { |name| File.join(dir, name) }
      FileUtils.mkdir_p(projects)
      File.write(File.join(projects[0], ".mcp.json"), JSON.generate("mcpServers" => { "a" => {} }))
      File.link(File.join(projects[0], ".mcp.json"), File.join(projects[1], ".mcp.json"))
      File.write(File.join(dir, ".claude.json"), JSON.generate("projects" => projects.map { |path| [path, {}] }.to_h))
      assert_includes finding_for(dir, "mcp.claude.configured").detail, "1 configured server "
    end
  end

  def test_workspace_scan_writes_no_git_trace_file
    in_tmpdir do |dir|
      assert system("/usr/bin/git", "init", "-q", File.join(dir, "repo"))
      names = %w[GIT_TRACE GIT_TRACE_SETUP GIT_TRACE2 GIT_TRACE2_EVENT]
      names.each { |name| ENV[name] = File.join(dir, "trace-#{name}") }
      File.write(File.join(dir, "global"), "[trace2]\n\tnormalTarget = #{dir}/trace-config\n")
      ENV["GIT_CONFIG_GLOBAL"] = File.join(dir, "global")
      finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner)
      assert_empty Dir[File.join(dir, "trace-*")]
    ensure
      (names + ["GIT_CONFIG_GLOBAL"]).each { |name| ENV.delete(name) }
    end
  end

  def test_workspace_root_behind_a_locked_folder_is_unknown_not_missing
    in_tmpdir do |dir|
      locked = File.join(dir, "locked")
      FileUtils.mkdir_p(File.join(locked, "root"))
      File.chmod(0, locked)
      context = AIOptimizer::CheckContext.new(
        home: dir, data_dir: dir, workspace_root: File.join(locked, "root"), path: "", runner: nil,
        platform: "darwin", architecture: "arm64", macos_version: "15.6"
      )
      assert_equal "unknown", AIOptimizer::WorkspaceCheck.new(context).call.first.status
    ensure
      File.chmod(0o700, locked)
    end
  end

  def test_workspace_scan_never_fetches_missing_objects
    in_tmpdir do |dir|
      source = File.join(dir, "source.git")
      work = filtered_repository(File.join(dir, "work"), "cat", workspace: false)
      assert system("/usr/bin/git", "clone", "-q", "--bare", work, source)
      assert system("/usr/bin/git", "-C", source, "config", "uploadpack.allowFilter", "true")
      assert system("/usr/bin/git", "-C", source, "config", "uploadpack.allowAnySHA1InWant", "true")
      FileUtils.rm_rf(work)
      repo = File.join(dir, "repo")
      assert system("/usr/bin/git", "clone", "-q", "--filter=tree:0", "--no-checkout", "file://#{source}", repo)
      objects = -> { Dir.glob(File.join(repo, ".git", "objects", "**", "*")).sort }
      before = objects.call

      finding = finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner)
      assert_includes finding.detail, "1 could not be checked"
      assert_equal before, objects.call
    end
  end

  def test_an_empty_git_folder_does_not_report_the_repository_above_it
    in_tmpdir do |dir|
      filtered_repository(dir, "cat")
      FileUtils.mkdir_p(File.join(dir, "child", ".git"))
      finding = finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner)
      assert_includes finding.detail, "0 with tracked changes; 1 could not be checked"
    end
  end

  def test_commands_in_the_current_folder_are_not_run
    in_tmpdir do |dir|
      File.write(File.join(dir, "codex"), "fixture")
      File.chmod(0o755, File.join(dir, "codex"))
      Dir.chdir(dir) { assert_equal "warn", finding_for(dir, "tools.codex.present", path: ":.").status }
    end
  end

  def test_skill_header_values_must_be_text
    in_tmpdir do |dir|
      skill = File.join(write_skill(dir, ".codex", "one", "x"), "SKILL.md")
      { %("name": one\n'description': "two") => 0, "name: []\ndescription: x" => 1, "name: one\ndescription: null" => 1 }.each do |header, invalid|
        File.write(skill, "---\n#{header}\n---\n")
        assert_includes finding_for(dir, "skills.inventory").detail, "#{invalid} invalid", header
      end
    end
  end

  def test_codex_arrays_cannot_extend_a_finished_table
    ["[mcp_servers.a]\nport = 0x_\n", "mcp_servers = {}\n[[mcp_servers.alpha.env]]\n", "[x]\n[[x]]\n"].each do |text|
      assert_raises(AIOptimizer::ConfigError) { AIOptimizer::CodexConfig.mcp_servers(text) }
    end
    assert_equal 1, AIOptimizer::CodexConfig.mcp_servers("[[x]]\na = 1\n[[x]]\na = 1\n[mcp_servers.alpha]\n[[mcp_servers.alpha.env]]\n")
  end

  def test_claude_version_format_is_recognized
    in_tmpdir do |dir|
      executable = File.join(dir, "claude")
      File.write(executable, "fixture")
      File.chmod(0o755, executable)
      runner = TestSupport::FakeCommandRunner.new("#{executable} --version" => { stdout: "2.1.354 (Claude Code)\n", stderr: "", status: 0 })
      assert_equal "2.1.354", finding_for(dir, "tools.claude.present", path: dir, runner: runner).detail
    end
  end

  def test_hard_linked_and_bundled_skills_are_not_copies
    in_tmpdir do |dir|
      original = File.join(write_skill(dir, ".claude", "same", "x"), "SKILL.md")
      linked = File.join(write_skill(dir, ".codex", "same", "x"), "SKILL.md")
      File.delete(linked)
      File.link(original, linked)
      write_skill(dir, ".claude", "creator", "mine")
      bundled = File.join(dir, ".codex", "skills", ".system", "creator")
      FileUtils.mkdir_p(bundled)
      File.write(File.join(bundled, "SKILL.md"), "---\nname: creator\ndescription: bundled\n---\n")
      assert_includes finding_for(dir, "skills.inventory").detail, "1 names shared across tool roots (1 linked to one file, 0 with matching SKILL.md, 0 with different"
    end
  end

  def test_a_touched_file_behind_a_filter_is_not_called_a_change
    in_tmpdir do |dir|
      repo = filtered_repository(File.join(dir, "repo"), "tr a-z A-Z", workspace: false)
      git = ["/usr/bin/git", "-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid"]
      File.write(File.join(repo, "plain"), "one")
      File.write(File.join(repo, "file"), "two")
      assert system(*git, "add", ".")
      assert system(*git, "commit", "-q", "-m", "filtered")
      File.utime(Time.now + 60, Time.now + 60, File.join(repo, "file"))
      scan = -> { finding_for(dir, "workspaces.inventory", runner: AIOptimizer::CommandRunner.new, engine: AIOptimizer::Scanner).detail }
      assert_includes scan.call, "0 with tracked changes; 1 could not be checked"
      File.write(File.join(repo, "plain"), "changed")
      assert_includes scan.call, "1 with tracked changes"
    end
  end

  def test_an_unknown_account_on_path_does_not_hide_other_tools
    in_tmpdir do |dir|
      executable = File.join(dir, "codex")
      File.write(executable, "fixture")
      File.chmod(0o755, executable)
      assert_equal "Codex is available", finding_for(dir, "tools.codex.present", path: "~no-such-account/bin:#{dir}",
        runner: TestSupport::FakeCommandRunner.new("#{executable} --version" => { stdout: "codex 1.2.3", stderr: "", status: 0 })).message
    end
  end
end
