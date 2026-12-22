# frozen_string_literal: true

require_relative "test_helper"

class ConfigTest < Minitest::Test
  def test_defaults_include_report_only_storage_warning_threshold
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)

      assert_equal 10 * 1024 * 1024 * 1024,
                   config.defaults.fetch("storage").fetch("warning_bytes")
    end
  end

  def test_invalid_storage_warning_threshold_falls_back_to_default
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)

      assert_equal 10 * 1024 * 1024 * 1024,
                   config.storage_warning_bytes("storage" => { "warning_bytes" => -1 })
      assert_equal 10 * 1024 * 1024 * 1024,
                   config.storage_warning_bytes("storage" => { "warning_bytes" => "large" })
    end
  end

  def test_default_data_dir_prefers_canonical_path_for_new_users
    in_tmpdir do |home|
      expected = File.join(home, "Library", "Application Support", "io.github.nyldn.ai-env-optimizer")

      assert_equal expected, AIOptimizer::Config.default_data_dir(home)
    end
  end

  def test_default_data_dir_preserves_an_existing_legacy_install
    in_tmpdir do |home|
      legacy = File.join(home, "Library", "Application Support", "io.github.nyldn.ai-optimizer")
      FileUtils.mkdir_p(legacy)

      assert_equal legacy, AIOptimizer::Config.default_data_dir(home)
    end
  end

  def test_round_trip_uses_private_permissions_and_preserves_unknown_keys
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      config.save(config.defaults.merge("future_key" => { "enabled" => true }))

      assert_equal true, config.load.fetch("future_key").fetch("enabled")
      assert_equal 0o600, File.stat(config.path).mode & 0o777
      assert_equal "ai-env-optimizer", JSON.parse(File.read(config.manifest_path)).fetch("owner")
    end
  end

  def test_existing_legacy_manifest_is_accepted_and_upgraded_on_save
    in_tmpdir do |dir|
      data_dir = File.join(dir, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(
        File.join(data_dir, "state-manifest.json"),
        JSON.generate("schema_version" => 1, "owner" => "ai-optimizer", "version" => "0.1.8")
      )
      config = AIOptimizer::Config.new(data_dir: data_dir, default_workspace_root: dir)

      config.save(config.defaults)

      assert_equal "ai-env-optimizer", JSON.parse(File.read(config.manifest_path)).fetch("owner")
    end
  end

  def test_invalid_json_never_replaces_last_valid_config
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      config.save(config.defaults)
      original = File.binread(config.path)

      assert_raises(AIOptimizer::ConfigError) { config.save_json("{not-json") }
      assert_equal original, File.binread(config.path)
    end
  end

  def test_refuses_symlinked_config_target
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      config.save(config.defaults) # owned, so only the link can be the reason to refuse
      target = File.join(dir, "outside.json")
      File.write(target, "{}")
      File.delete(config.path)
      File.symlink(target, config.path)

      assert_raises(AIOptimizer::OwnershipError) { config.save(config.defaults) }
      assert_equal "{}", File.read(target)
    end
  end

  def test_refuses_to_claim_nonempty_unowned_data_directory
    in_tmpdir do |dir|
      data_dir = File.join(dir, "data")
      FileUtils.mkdir_p(File.join(data_dir, "backups"))
      protected_file = File.join(data_dir, "backups", "existing.bak")
      File.write(protected_file, "keep me")
      config = AIOptimizer::Config.new(data_dir: data_dir, default_workspace_root: dir)

      assert_raises(AIOptimizer::OwnershipError) { config.save(config.defaults) }
      assert_equal "keep me", File.read(protected_file)
      refute File.exist?(config.manifest_path)
    end
  end

  def test_values_of_the_wrong_type_are_configuration_errors
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      config.save(config.defaults)
      [{ "workspace_root" => 5 }, { "schedule" => [] }].each do |values|
        File.write(config.path, JSON.generate(values))
        assert_raises(AIOptimizer::ConfigError) { config.load }
      end
    end
  end

  def test_unowned_directory_is_refused_without_changing_its_permissions
    ["[]", JSON.generate("other" => { "owner" => "ai-env-optimizer" })].each do |manifest|
      in_tmpdir do |dir|
        data_dir = File.join(dir, "data")
        Dir.mkdir(data_dir)
        File.chmod(0o755, data_dir)
        File.write(File.join(data_dir, "state-manifest.json"), manifest)
        config = AIOptimizer::Config.new(data_dir: data_dir, default_workspace_root: dir)

        assert_raises(AIOptimizer::OwnershipError) { config.claim }
        assert_equal 0o755, File.stat(data_dir).mode & 0o777
      end
    end
  end

  def test_unreadable_configuration_is_a_configuration_error
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      config.save(config.defaults)
      File.chmod(0, config.path)
      assert_raises(AIOptimizer::ConfigError) { config.load }
    end
  end

  def test_a_link_to_a_missing_configuration_is_not_an_absent_one
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      config.save(config.defaults)
      File.delete(config.path)
      File.symlink(File.join(dir, "missing"), config.path)
      assert_raises(AIOptimizer::OwnershipError) { config.load }
    end
  end

  def test_a_file_that_already_has_the_temporary_name_survives
    in_tmpdir do |dir|
      target = File.join(dir, "target")
      existing = File.join(dir, ".target.#{Process.pid}.00000000.tmp")
      File.write(existing, "keep")
      SecureRandom.stub(:hex, "00000000") do
        assert_raises(Errno::EEXIST) { AIOptimizer::TemporaryFile.replace(target, "new", 0o600) }
      end
      assert_equal ["keep", false], [File.read(existing), File.exist?(target)]
    end
  end

  RECEIPT = {
    "schema_version" => 1, "product" => "ai-env-optimizer", "generated_at" => "2026-10-01T01:00:00Z",
    "status" => "passed", "exit_code" => 0, "summary" => { "pass" => 1 }
  }.freeze
  LAUNCHER = "ai-optimizer-maintenance-v1-0123456789ab"
  LAUNCHER_TEXT = "#!/bin/sh\nexec '/opt/ai-optimizer' run-maintenance\n"

  def legacy_state(dir, files)
    files.each do |name, content|
      path = File.join(dir, "data", name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
    File.chmod(0o755, File.join(dir, "data"))
    AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
  end

  def test_state_that_0_3_left_without_a_manifest_is_adopted
    [
      { "reports/latest-run.json" => JSON.generate(RECEIPT), "logs/daily.out.log" => "" }, # Homebrew service
      { "bin/#{LAUNCHER}" => LAUNCHER_TEXT, "logs/daily.out.log" => "" }, # scheduled, not run yet
      { "bin/#{LAUNCHER}" => LAUNCHER_TEXT, "reports/latest-run.json" => JSON.generate(RECEIPT) }
    ].each do |files|
      in_tmpdir do |dir|
        config = legacy_state(dir, files)
        config.claim
        assert File.exist?(config.manifest_path)
      end
    end
  end

  def test_a_folder_that_only_resembles_old_state_is_refused_unchanged
    receipt = JSON.generate(RECEIPT)
    [
      { "reports/latest-run.json" => JSON.generate("product" => "ai-env-optimizer", "mine" => 1) },
      { "reports/latest-run.json" => receipt, "photos/one" => "keep" },
      { "reports/latest-run.json" => receipt, "bin/tool" => "keep" },
      { "bin/#{LAUNCHER}" => "#!/bin/sh\necho mine\n" },
      { "logs/daily.out.log" => "" }
    ].each do |files|
      in_tmpdir do |dir|
        config = legacy_state(dir, files)
        assert_raises(AIOptimizer::OwnershipError) { config.claim }
        assert_equal 0o755, File.stat(config.data_dir).mode & 0o777
        files.each { |name, content| assert_equal content, File.read(File.join(config.data_dir, name)) }
      end
    end
  end

  def test_an_impossible_schedule_time_is_invalid
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"), default_workspace_root: dir)
      [{ "hour" => 99 }, { "minute" => 60 }, { "hour" => "21" }].each do |schedule|
        config.save(config.defaults.merge("schedule" => schedule))
        assert_raises(AIOptimizer::ConfigError) { config.load }
      end
    end
  end

  def test_claiming_the_data_folder_removes_inherited_access
    in_tmpdir do |dir|
      data = File.join(dir, "data")
      Dir.mkdir(data)
      assert system("/bin/chmod", "+a", "everyone allow list,search,add_file,delete_child,file_inherit,directory_inherit", data)
      FileUtils.mkdir_p(File.join(data, "logs"))
      AIOptimizer::TemporaryFile.create(data, "x", "", 0o600).tap { |path| File.delete(path) }
      File.delete(*Dir.glob(File.join(data, "logs", "*")))
      Dir.rmdir(File.join(data, "logs"))
      AIOptimizer::Config.new(data_dir: data).claim
      FileUtils.mkdir_p(File.join(data, "logs"))
      listing, = Open3.capture2("/bin/ls", "-lde", data, File.join(data, "logs"))
      refute_includes listing, "allow"
    end
  end

  def test_a_volume_without_access_lists_can_be_written_to
    in_tmpdir do |dir|
      path = File.join(dir, "file")
      File.write(path, "x")
      AIOptimizer::TemporaryFile.stub(:system, false) do
        assert_nil AIOptimizer::TemporaryFile.remove_access_lists(path)
        assert system("/bin/chmod", "+a", "everyone allow read", path)
        assert_raises(Errno::EPERM) { AIOptimizer::TemporaryFile.remove_access_lists(path) }
      end
    end
  end

  def test_claiming_the_data_folder_leaves_folders_behind_a_link_alone
    in_tmpdir do |dir|
      config = AIOptimizer::Config.new(data_dir: File.join(dir, "data"))
      config.claim
      other = File.join(dir, "other", "history")
      FileUtils.mkdir_p(other)
      assert system("/bin/chmod", "+a", "everyone allow list", other)
      File.symlink(File.dirname(other), File.join(dir, "data", "reports"))
      config.claim
      assert_includes Open3.capture2("/bin/ls", "-lde", other).first, "allow"
    end
  end
end
