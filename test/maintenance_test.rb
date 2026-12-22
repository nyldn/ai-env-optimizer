# frozen_string_literal: true

require_relative "test_helper"

class MaintenanceTest < Minitest::Test
  def storage_report(allocated:, protected:, reclaimable:, unknown:)
    Struct.new(:summary).new(
      {
        "allocated_bytes" => allocated,
        "protected_bytes" => protected,
        "reclaimable_bytes" => reclaimable,
        "unknown_sources" => unknown
      }
    )
  end

  def test_receipt_carries_the_canonical_and_legacy_product_names
    in_tmpdir do |dir|
      receipt = AIOptimizer::Maintenance.new(
        data_dir: dir,
        clock: -> { Time.local(2026, 8, 23, 21, 0, 0) },
        doctor: -> { AIOptimizer::Report.new([], generated_at: Time.utc(2026, 8, 24, 1, 0, 0)) }
      ).run

      assert_equal "ai-env-optimizer", receipt.fetch("product")
      assert_includes receipt.fetch("compatibility").fetch("legacy_names"), "ai-optimizer"
      assert_equal receipt, JSON.parse(File.read(File.join(dir, "reports", "latest-run.json")))
    end
  end

  def test_inside_window_records_report_only_storage_warning
    in_tmpdir do |dir|
      receipt = AIOptimizer::Maintenance.new(
        data_dir: dir,
        clock: -> { Time.local(2026, 8, 23, 21, 0, 0) },
        doctor: -> { AIOptimizer::Report.new([], generated_at: Time.utc(2026, 8, 24, 1, 0, 0)) },
        storage: lambda {
          storage_report(
            allocated: 12_000_000_000,
            protected: 9_000_000_000,
            reclaimable: 3_000_000_000,
            unknown: 2
          )
        },
        warning_bytes: 10 * 1024 * 1024 * 1024
      ).run

      assert_equal 12_000_000_000, receipt.fetch("storage").fetch("allocated_bytes")
      assert_equal "warning", receipt.fetch("storage").fetch("status")
      assert_equal 9_000_000_000, receipt.fetch("storage").fetch("protected_bytes")
      assert_equal 3_000_000_000, receipt.fetch("storage").fetch("reclaimable_bytes")
      assert_equal 2, receipt.fetch("storage").fetch("unknown_sources")
    end
  end

  def test_outside_window_does_not_scan_storage
    in_tmpdir do |dir|
      storage_calls = 0
      receipt = AIOptimizer::Maintenance.new(
        data_dir: dir,
        clock: -> { Time.local(2026, 8, 23, 12, 0, 0) },
        doctor: -> { raise "doctor must not run" },
        storage: lambda {
          storage_calls += 1
          raise "storage must not run"
        }
      ).run

      assert_equal "skipped_outside_window", receipt.fetch("status")
      assert_equal 0, storage_calls
      refute receipt.key?("storage")
    end
  end

  def test_unknown_sources_below_the_threshold_are_not_healthy
    { 0 => "healthy", 1 => "unknown" }.each do |unknown, expected|
      in_tmpdir do |dir|
        receipt = AIOptimizer::Maintenance.new(
          data_dir: dir, clock: -> { Time.local(2026, 8, 23, 21, 0, 0) },
          doctor: -> { AIOptimizer::Report.new([], generated_at: Time.utc(2026, 8, 24, 1, 0, 0)) },
          storage: -> { storage_report(allocated: 1, protected: 1, reclaimable: 0, unknown: unknown) }
        ).run
        assert_equal expected, receipt.fetch("storage").fetch("status")
      end
    end
  end

  def test_maintenance_leaves_an_eligible_old_cache_file_in_place
    in_tmpdir do |home|
      cached = File.join(home, "Library", "Application Support", "Claude", "Cache", "old")
      FileUtils.mkdir_p([File.dirname(cached), File.join(home, ".Trash")])
      File.write(cached, "x" * 8_192)
      old = Time.now - (400 * 86_400)
      File.utime(old, old, cached)
      data = File.join(home, "data")
      sources = AIOptimizer::StorageCatalog.new(home: home, data_dir: data).sources
      scan = -> { AIOptimizer::StorageScanner.new(sources: sources, home: home, data_dir: data).scan }

      refuse = ->(*_arguments, **_options) { raise "maintenance must not prepare or apply cleanup" }
      maintenance = AIOptimizer::Maintenance.new(
        data_dir: data, clock: -> { Time.local(2026, 8, 23, 21, 0, 0) },
        doctor: -> { AIOptimizer::Report.new([], generated_at: Time.utc(2026, 8, 24, 1, 0, 0)) },
        storage: -> { AIOptimizer::StorageReport.new(scan.call) }, warning_bytes: 1
      )
      receipt = AIOptimizer::CleanupPlanner.stub(:new, refuse) do
        AIOptimizer::CleanupExecutor.stub(:new, refuse) { maintenance.run }
      end

      assert_equal "warning", receipt.fetch("storage").fetch("status")
      assert_operator receipt.fetch("storage").fetch("reclaimable_bytes"), :>, 0
      assert File.file?(cached)
      assert_empty Dir.children(File.join(home, ".Trash"))
    end
  end

  def report_with(statuses)
    AIOptimizer::Report.new(statuses.map do |id, (status, unchecked)|
      AIOptimizer::Finding.new(id: id, category: "test", status: status, message: "private message", unchecked: unchecked || [])
    end)
  end

  def nightly(dir, day, statuses, allocated: 0, unknown: 0, notices: [], doctor: -> { report_with(statuses) }, **options)
    AIOptimizer::Maintenance.new(
      data_dir: dir,
      clock: -> { Time.local(2026, 8, 1, 21, 0, 0) + (day * 86_400) },
      doctor: doctor,
      storage: -> { storage_report(allocated: allocated, protected: allocated, reclaimable: 0, unknown: unknown) },
      warning_bytes: 100,
      notifier: ->(message) { notices << message }, **options
    ).run
  end

  def history(dir)
    Dir.children(File.join(dir, "reports", "history")).sort
  end

  def test_first_run_is_a_silent_baseline_and_repeated_problems_stay_silent
    in_tmpdir do |dir|
      notices = []
      first = nightly(dir, 0, { "a.one" => "warn" }, allocated: 200, notices: notices)
      second = nightly(dir, 1, { "a.one" => "warn" }, allocated: 300, notices: notices)

      assert_nil first.fetch("changes")
      assert_equal({ "a.one" => "warn", "storage.size" => "warn" }, first.fetch("problems"))
      assert_equal({ "new" => [], "worsened" => [], "resolved" => [] }, second.fetch("changes"))
      assert_empty notices
    end
  end

  def test_only_new_or_worsened_problems_notify
    in_tmpdir do |dir|
      notices = []
      nightly(dir, 0, { "a.gone" => "warn", "a.worse" => "warn", "a.better" => "fail" }, notices: notices)
      changed = nightly(dir, 1, { "a.new" => "warn", "a.worse" => "fail", "a.better" => "warn", "a.ok" => "pass" }, notices: notices)

      assert_equal({ "new" => %w[a.new], "worsened" => %w[a.worse], "resolved" => %w[a.gone] }, changed.fetch("changes"))
      assert_equal 1, notices.length
      assert_includes notices.first, "New: a.new. Worse: a.worse."
      refute_includes notices.first, "private message"

      nightly(dir, 2, {}, notices: notices)
      assert_equal 1, notices.length
    end
  end

  def test_a_problem_that_eases_is_neither_new_nor_resolved
    in_tmpdir do |dir|
      notices = []
      nightly(dir, 0, { "a.one" => "fail", "a.two" => "unknown" }, notices: notices)
      eased = nightly(dir, 1, { "a.one" => "unknown", "a.two" => "warn" }, notices: notices)
      assert_equal({ "new" => [], "worsened" => [], "resolved" => [] }, eased.fetch("changes"))
      assert_empty notices
      assert_equal %w[a.two], nightly(dir, 2, { "a.one" => "warn", "a.two" => "unknown" }, notices: notices).fetch("changes").fetch("worsened")
    end
  end

  def test_damaged_and_future_receipts_are_not_used_for_comparison
    in_tmpdir do |dir|
      nightly(dir, 0, { "a.one" => "warn" })
      nightly(dir, 9, { "a.future" => "warn" })
      %w[run-20260802T120000Z.json run-20260802T130000Z.json].zip(["{", "{}"]).each do |name, content|
        File.write(File.join(dir, "reports", "history", name), content)
      end
      File.symlink(File.join(dir, "missing"), File.join(dir, "reports", "history", "run-20260802T140000Z.json"))

      assert_equal({ "new" => ["a.two"], "worsened" => [], "resolved" => ["a.one"] }, nightly(dir, 2, { "a.two" => "warn" }).fetch("changes"))
    end
  end

  def test_skipped_and_incomplete_runs_do_not_replace_the_baseline
    in_tmpdir do |dir|
      notices = []
      nightly(dir, 0, { "a.one" => "warn" }, notices: notices)
      AIOptimizer::Maintenance.new(
        data_dir: dir, clock: -> { Time.local(2026, 8, 2, 12, 0, 0) }, doctor: -> { raise "must not run" },
        notifier: ->(message) { notices << message }
      ).run
      assert_empty notices
      incomplete = nightly(dir, 1, {}, notices: notices, doctor: -> { raise "private failure" })

      assert_equal "unknown", incomplete.fetch("status")
      assert_equal "RuntimeError", incomplete.fetch("reason")
      assert_equal 1, history(dir).length
      assert_equal 1, notices.length
      assert_includes notices.first, "could not complete"
      refute_includes notices.first, "private failure"
      assert_empty nightly(dir, 2, { "a.one" => "warn" }).fetch("changes").fetch("new")
    end
  end

  def test_history_keeps_thirty_days_and_only_removes_its_own_receipts
    in_tmpdir do |dir|
      nightly(dir, 0, {})
      oldest = history(dir).first
      notes = %w[keep-me.json run-20200101T000000Z.json].map { |name| File.join(dir, "reports", "history", name) }
      notes.each { |note| File.write(note, "{}") }
      nightly(dir, 30, {})
      assert_equal 4, history(dir).length
      nightly(dir, 31, {})

      assert_equal 4, history(dir).length
      assert notes.all? { |note| File.exist?(note) }
      refute_includes history(dir), oldest
      assert_equal 0o600, File.stat(File.join(dir, "reports", "history", history(dir).grep(/run-/).last)).mode & 0o777
    end
  end

  def test_skipped_and_incomplete_runs_also_remove_expired_receipts
    [12, 21].each do |hour|
      in_tmpdir do |dir|
        2.times { |day| nightly(dir, day, { "a.one" => "warn" }) }
        folder = File.join(dir, "reports", "history")
        FileUtils.cp(File.join(folder, history(dir).first), File.join(folder, "run-20990101T010000Z.json")) # a clock error
        File.write(File.join(folder, "run-20260901T010000Z.json"), "{ damaged")
        AIOptimizer::Maintenance.new(data_dir: dir, clock: -> { Time.local(2026, 9, 15, hour, 0, 0) }, doctor: -> { raise "x" }).run
        # The newest one stays, or a Mac that was never awake in the evening would lose its baseline.
        assert_equal 3, history(dir).length
        assert_equal ["a.two"], nightly(dir, 50, { "a.one" => "warn", "a.two" => "warn" }).fetch("changes").fetch("new")
      end
    end
  end

  def test_only_a_problem_that_was_not_checked_again_stays_open
    in_tmpdir do |dir|
      notices = []
      nightly(dir, 0, { "a.hidden" => "warn", "a.gone" => "warn", "b.gone" => "warn" }, allocated: 200, notices: notices)
      hidden = nightly(dir, 1, { "a.broken" => ["unknown", ["a.hidden"]] }, notices: notices)
      assert_equal({ "new" => ["a.broken"], "worsened" => [], "resolved" => %w[a.gone b.gone storage.size] }, hidden.fetch("changes"))
      assert_equal "warn", hidden.fetch("problems").fetch("a.hidden")

      assert_equal({ "new" => [], "worsened" => [], "resolved" => ["a.broken"] },
                   nightly(dir, 2, { "a.hidden" => "warn" }, notices: notices).fetch("changes"))
      assert_equal ["a.hidden"], nightly(dir, 3, {}, notices: notices).fetch("changes").fetch("resolved")
      assert_equal 1, notices.length
    end
  end

  def test_a_failed_pruning_does_not_lose_the_run
    in_tmpdir do |dir|
      nightly(dir, 0, {})
      File.stub(:delete, ->(*) { raise Errno::EACCES }) do
        assert_equal "passed", nightly(dir, 40, { "a.one" => "warn" }).fetch("status")
      end
      assert_equal 2, history(dir).length
    end
  end

  def test_storage_that_could_not_be_measured_does_not_resolve_a_size_warning
    in_tmpdir do |dir|
      nightly(dir, 0, {}, allocated: 200)
      assert_equal [], nightly(dir, 1, {}, allocated: 50, unknown: 1).fetch("changes").fetch("resolved")
      assert_equal %w[storage.size storage.unknown_sources], nightly(dir, 2, {}, allocated: 50).fetch("changes").fetch("resolved")
    end
  end

  def test_a_run_whose_receipt_cannot_be_saved_is_not_a_baseline
    in_tmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "reports"))
      File.symlink(File.join(dir, "elsewhere"), File.join(dir, "reports", "latest-run.json"))
      assert_raises(AIOptimizer::OwnershipError) { nightly(dir, 0, {}) }
      refute File.exist?(File.join(dir, "reports", "history"))
      refute File.exist?(File.join(dir, "elsewhere"))
    end
  end

  def test_a_history_that_cannot_be_listed_is_not_taken_for_a_first_run
    in_tmpdir do |dir|
      nightly(dir, 0, { "a.one" => "warn" })
      File.chmod(0o300, File.join(dir, "reports", "history"))
      receipt = nightly(dir, 1, { "a.two" => "warn" })
      File.chmod(0o700, File.join(dir, "reports", "history"))
      assert_equal %w[unknown Errno::EACCES], receipt.values_at("status", "reason")
    end
  end

  def test_failed_notification_does_not_fail_the_run
    in_tmpdir do |dir|
      nightly(dir, 0, {})
      receipt = AIOptimizer::Maintenance.new(
        data_dir: dir, clock: -> { Time.local(2026, 8, 2, 21, 0, 0) },
        doctor: -> { report_with("a.new" => "warn") }, notifier: ->(_message) { raise "no session" }
      ).run

      assert_equal "passed", receipt.fetch("status")
      assert_equal receipt, JSON.parse(File.read(File.join(dir, "reports", "latest-run.json")))
    end
  end

  def test_receipts_behind_a_symlinked_folder_are_never_removed
    %w[reports reports/history].each do |linked|
      in_tmpdir do |dir|
        2.times { |day| nightly(dir, day, {}) }
        outside = File.join(dir, "outside")
        File.rename(File.join(dir, linked), outside)
        File.symlink(outside, File.join(dir, linked))
        AIOptimizer::Maintenance.remove_history(dir)
        assert_equal 2, history(dir).length, linked
      end
    end
  end

  def test_a_receipt_with_an_impossible_date_does_not_stop_the_run
    in_tmpdir do |dir|
      nightly(dir, 0, { "a.one" => "warn" })
      path = File.join(dir, "reports", "history", history(dir).first)
      File.write(path, File.read(path).sub(/2026-08-0\dT/, "2026-99-99T"))
      receipt = AIOptimizer::Maintenance.new(data_dir: dir, clock: -> { Time.local(2026, 9, 15, 12, 0, 0) }).run
      assert_equal "skipped_outside_window", receipt.fetch("status")
      assert_equal 1, history(dir).length
    end
  end

  def test_symlinked_history_directory_is_refused
    in_tmpdir do |dir|
      outside = File.join(dir, "outside")
      FileUtils.mkdir_p([outside, File.join(dir, "reports")])
      File.symlink(outside, File.join(dir, "reports", "history"))

      assert_equal "unknown", nightly(dir, 0, {}).fetch("status")
      assert_empty Dir.children(outside)
    end
  end

  def test_storage_that_fails_does_not_discard_the_other_results
    in_tmpdir do |dir|
      nightly(dir, 0, { "a.old" => "warn" }, allocated: 200)
      receipt = nightly(dir, 1, { "a.new" => "warn" }, storage: -> { raise AIOptimizer::InternalError, "overlapping" })
      assert_equal "passed", receipt.fetch("status")
      assert_equal({ "status" => "unknown" }, receipt.fetch("storage"))
      assert_equal({ "new" => %w[a.new storage.inventory], "worsened" => [], "resolved" => %w[a.old] }, receipt.fetch("changes"))
      assert_equal receipt, AIOptimizer::Maintenance.latest_receipt(dir)
    end
  end

  def test_disk_preview_runs_once_a_week_and_notifies_once_about_a_large_result
    in_tmpdir do |dir|
      runs = 0
      notices = []
      disk = -> { runs += 1; { "items" => 3, "reclaimable_bytes" => 6 * 1000**3, "unknown_sizes" => 0 } }
      nightly(dir, 0, {}, notices: notices)
      receipts = (1..8).map { |day| nightly(dir, day, {}, notices: notices, disk: disk) }
      assert_equal 2, runs
      assert_equal 2, receipts.map { |receipt| receipt.dig("disk", "checked_at") }.uniq.length
      assert_equal ["New: disk.reclaimable. Run ai-env-optimizer report."], notices
      assert_equal receipts.last, AIOptimizer::Maintenance.latest_receipt(dir)
    end
  end

  def test_a_disk_preview_with_unknown_sizes_does_not_resolve_a_warning
    in_tmpdir do |dir|
      nightly(dir, 0, {}, disk: -> { { "items" => 3, "reclaimable_bytes" => 6 * 1000**3, "unknown_sizes" => 0 } })
      unsure = nightly(dir, 8, {}, disk: -> { { "items" => 3, "reclaimable_bytes" => 0, "unknown_sizes" => 3 } })
      assert_equal({ "disk.reclaimable" => "warn" }, unsure.fetch("problems"))
      assert_empty unsure.fetch("changes").fetch("resolved")
      assert_equal unsure, AIOptimizer::Maintenance.latest_receipt(dir)
    end
  end

  def test_turning_the_disk_preview_off_is_not_reported_as_resolved
    in_tmpdir do |dir|
      nightly(dir, 0, {}, disk: -> { { "items" => 3, "reclaimable_bytes" => 6 * 1000**3, "unknown_sizes" => 0 } })
      off = nightly(dir, 1, {})
      assert_equal({ "new" => [], "worsened" => [], "resolved" => [] }, off.fetch("changes"))
      assert_empty off.fetch("problems")
    end
  end

  def test_a_failed_disk_preview_is_repeated_and_resolves_nothing
    in_tmpdir do |dir|
      large = -> { { "items" => 3, "reclaimable_bytes" => 6 * 1000**3, "unknown_sizes" => 0 } }
      failing = -> { raise AIOptimizer::InternalError, "private" }
      nightly(dir, 0, {}, disk: large)
      failed = nightly(dir, 8, {}, disk: failing)
      assert_equal "unknown", failed.dig("disk", "status")
      assert_equal({ "new" => %w[disk.preview], "worsened" => [], "resolved" => [] }, failed.fetch("changes"))
      small = -> { { "items" => 0, "reclaimable_bytes" => 0, "unknown_sizes" => 0 } }
      assert_equal %w[disk.preview disk.reclaimable], nightly(dir, 9, {}, disk: small).fetch("changes").fetch("resolved")
    end
  end

  def test_a_disk_preview_that_waits_for_another_run_changes_nothing
    in_tmpdir do |dir|
      busy = -> { raise AIOptimizer::DiskCleanup::Busy, "private" }
      nightly(dir, 0, {}, disk: -> { { "items" => 3, "reclaimable_bytes" => 6 * 1000**3, "unknown_sizes" => 0 } })
      later = nightly(dir, 8, {}, disk: busy)
      assert_equal({ "disk.reclaimable" => "warn" }, later.fetch("problems"))
      assert_equal({ "new" => [], "worsened" => [], "resolved" => [] }, later.fetch("changes"))
      in_tmpdir { |other| assert_empty nightly(other, 0, {}, disk: busy).fetch("problems") }
    end
  end

  def test_a_run_without_a_scan_does_not_resolve_a_workspace_problem
    in_tmpdir do |dir|
      nightly(dir, 0, { "workspaces.inventory" => "warn" })
      unscanned = nightly(dir, 1, { "a.other" => "pass" })
      assert_equal({ "workspaces.inventory" => "warn" }, unscanned.fetch("problems"))
      assert_equal ["workspaces.inventory"], nightly(dir, 2, { "workspaces.inventory" => "info" }).fetch("changes").fetch("resolved")
    end
  end
end
