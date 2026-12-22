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

  def test_agentation_atk_launch_agent_counts_as_installed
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
      assert_equal "pass", finding.status
      assert_includes finding.message, "Agentation"
    end
  end

  def test_claude_mem_plugin_counts_as_installed
    in_tmpdir do |dir|
      plugin = File.join(dir, ".codex", "plugins", "cache", "claude-mem-local", "claude-mem", "13.15.3")
      FileUtils.mkdir_p(plugin)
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
    context = AIOptimizer::CheckContext.new(
      home: dir, data_dir: File.join(dir, "data"), workspace_root: dir,
      path: path, runner: runner,
      platform: "darwin", architecture: "arm64", macos_version: "15.6"
    )
    engine.new(context).run.findings.find { |item| item.id == id }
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
      assert_includes detail, "4 configured servers (2 user, 1 across 1 project, 1 in settings.json)"
      refute_includes detail, "/private"
    end
  end

  def test_only_shared_skills_with_different_content_warn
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
      assert_equal "warn", divergent.status
      assert_includes divergent.detail, "1 shared skill name"
      refute_includes divergent.to_h.to_s, "private-drift"
    end
  end

  def test_failed_git_status_is_not_reported_as_clean
    in_tmpdir do |dir|
      repo = File.join(dir, "private-repo")
      FileUtils.mkdir_p(File.join(repo, ".git"))
      command = "/usr/bin/git -C #{repo} status --porcelain --untracked-files=no"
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
end
