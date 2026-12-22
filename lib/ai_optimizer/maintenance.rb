# frozen_string_literal: true

require "fileutils"
require "json"
require "time"

module AIOptimizer
  class Maintenance
    RECEIPT_KEYS = %w[schema_version product compatibility generated_at status exit_code summary storage disk problems changes reason].freeze
    RECEIPT_EXIT_CODES = { "passed" => 0, "failed" => 1, "unknown" => 3, "skipped_outside_window" => 0 }.freeze
    STORAGE_KEYS = %w[allocated_bytes protected_bytes reclaimable_bytes unknown_sources].freeze
    DISK_KEYS = %w[status items reclaimable_bytes unknown_sizes checked_at].freeze
    DISK_WARNING_BYTES = 5 * 1000**3
    DISK_PREVIEW_SECONDS = 13 * 43_200 # half a day less than a week, so the weekday stays the same
    HISTORY_DAYS = 30
    HISTORY_NAME = /\Arun-\d{8}T\d{6}Z\.json\z/.freeze
    PROBLEM_ID = /\A[a-z0-9_.]+\z/.freeze
    REASON = /\A[A-Z][A-Za-z0-9_:]*\z/.freeze # the class of an error, never its message
    PROBLEM_RANKS = { "warn" => 1, "unknown" => 2, "fail" => 3 }.freeze

    attr_reader :data_dir

    # Returns the last receipt, or nil if there is none. Only the shape this product writes is
    # accepted, which keeps other content out of the report but does not prove who wrote it.
    def self.latest_receipt(data_dir)
      read_receipt(data_dir, "reports", "latest-run.json")
    end

    def self.read_receipt(data_dir, *names)
      parts = (0..names.length).map { |count| File.join(data_dir, *names.first(count)) }
      path = parts.last
      return nil unless StorageWalk.present?(path)
      if parts.any? { |item| File.symlink?(item) } || !File.file?(path)
        raise OwnershipError, "latest report must not be behind a symlink"
      end

      receipt = JSON.parse(File.binread(path))
      raise InternalError, "latest report is invalid" unless valid_receipt?(receipt)

      receipt
    rescue JSON::ParserError
      raise InternalError, "latest report is invalid"
    end

    # The newest receipt of a completed run up to a time. Damaged receipts, and ones dated after
    # a clock correction, are passed over.
    def self.last_completed(data_dir, time = Time.now)
      last_completed_entry(data_dir, time).last
    end

    # The file name and the content of that receipt, or an empty list.
    def self.last_completed_entry(data_dir, time)
      history = File.join(data_dir, "reports", "history")
      return [] unless File.directory?(history)

      names = Dir.children(history).grep(HISTORY_NAME).select { |name| name <= history_name(time) }
      names.sort.reverse_each do |name|
        receipt = read_receipt(data_dir, "reports", "history", name)
        return [name, receipt] if receipt && receipt.key?("problems")
      rescue InternalError, OwnershipError, SystemCallError
        next
      end
      []
    end

    # Deletes only valid receipts; another file with a receipt's name is kept, and so is one that
    # cannot be deleted. scripts/uninstall.sh calls this without a block.
    def self.remove_history(data_dir)
      history = File.join(data_dir, "reports", "history")
      return if File.symlink?(File.dirname(history)) || File.symlink?(history) || !File.directory?(history)

      names = Dir.children(history).grep(HISTORY_NAME)
      names = yield(names) if block_given?
      names.each do |name|
        read_receipt(data_dir, "reports", "history", name)
        File.delete(File.join(history, name))
      rescue InternalError, OwnershipError, SystemCallError
        next
      end
    rescue SystemCallError
      nil
    end

    def self.history_name(time)
      "run-#{time.getutc.strftime("%Y%m%dT%H%M%SZ")}.json"
    end

    def self.valid_receipt?(receipt)
      return false unless receipt.is_a?(Hash) && (receipt.keys - RECEIPT_KEYS).empty?

      storage = receipt.fetch("storage", { "status" => "healthy" })
      ([Config::PRODUCT_ID] + Config::LEGACY_PRODUCT_IDS).include?(receipt["product"]) &&
        [nil, { "legacy_names" => Config::LEGACY_PRODUCT_IDS }].include?(receipt["compatibility"]) &&
        receipt["schema_version"].is_a?(Integer) &&
        RECEIPT_EXIT_CODES.key?(receipt["status"]) && RECEIPT_EXIT_CODES[receipt["status"]] == receipt["exit_code"] &&
        receipt["generated_at"].to_s.match?(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/) &&
        counts?(receipt["summary"], Finding::STATUSES) && storage.is_a?(Hash) &&
        %w[healthy warning unknown].include?(storage["status"]) &&
        counts?(storage.reject { |key, _value| key == "status" }, STORAGE_KEYS) &&
        disk?(receipt["disk"]) && problems?(receipt.fetch("problems", {})) && changes?(receipt["changes"]) &&
        (!receipt.key?("reason") || receipt["reason"].to_s.match?(REASON))
    end
    private_class_method :valid_receipt?

    def self.counts?(value, keys)
      value.is_a?(Hash) && (value.keys - keys).empty? && value.values.all? { |count| count.is_a?(Integer) && count >= 0 }
    end
    private_class_method :counts?

    def self.disk?(value)
      return true if value.nil?

      value.is_a?(Hash) && %w[complete unknown].include?(value["status"]) && (value.keys - DISK_KEYS).empty? &&
        counts?(value.reject { |key, _item| %w[status checked_at].include?(key) }, DISK_KEYS) &&
        value["checked_at"].to_s.match?(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/)
    end
    private_class_method :disk?

    def self.problems?(value)
      value.is_a?(Hash) && ids?(value.keys) && value.values.all? { |status| PROBLEM_RANKS.key?(status) }
    end
    private_class_method :problems?

    def self.changes?(value)
      value.nil? || (value.is_a?(Hash) && value.keys.sort == %w[new resolved worsened] && value.values.all? { |ids| ids?(ids) })
    end
    private_class_method :changes?

    def self.ids?(value)
      value.is_a?(Array) && value.all? { |id| id.is_a?(String) && id.match?(PROBLEM_ID) }
    end
    private_class_method :ids?

    def initialize(data_dir:, clock: -> { Time.now }, doctor: nil, storage: nil, disk: nil,
                   warning_bytes: Config::DEFAULT_STORAGE_WARNING_BYTES,
                   notifier: ->(_message) {})
      @data_dir = File.expand_path(data_dir)
      @clock = clock
      @doctor = doctor
      @storage = storage
      @disk = disk
      @notifier = notifier
      @warning_bytes = if warning_bytes.is_a?(Integer) && warning_bytes.positive?
                         warning_bytes
                       else
                         Config::DEFAULT_STORAGE_WARNING_BYTES
                       end
    end

    def run
      time = @clock.call
      receipt = if Scheduler.inside_window?(time)
                  run_doctor(time)
                else
                  base_receipt(time).merge(
                    "status" => "skipped_outside_window",
                    "exit_code" => 0,
                    "summary" => {}
                  )
                end
      write_receipt(receipt)
      # After the latest receipt, so that a run whose receipt could not be saved is never compared with.
      write_json(File.join(history_dir, self.class.history_name(time)), receipt) if receipt.key?("problems")
      remove_expired(time)
      notify_new_problems(receipt)
      receipt
    rescue StandardError => error
      time ||= Time.now
      receipt = base_receipt(time).merge(
        "status" => "unknown",
        "exit_code" => 3,
        "summary" => {},
        "reason" => error.class.name
      )
      write_receipt(receipt)
      remove_expired(time)
      notify("The evening check could not complete. Run ai-env-optimizer report.")
      receipt
    end

    private

    def run_doctor(time)
      report = @doctor.call
      code = report.exit_code
      receipt = base_receipt(time).merge(
        "status" => code.zero? ? "passed" : "failed",
        "exit_code" => code,
        "summary" => report.summary
      )
      receipt = receipt.merge("storage" => storage_summary) if @storage
      last = self.class.last_completed(data_dir, time)
      receipt = receipt.merge("disk" => disk_summary(last && last["disk"], time)) if @disk
      problems = problems_in(report, receipt["storage"], receipt["disk"])
      return receipt.merge("problems" => problems, "changes" => nil) unless last

      previous = last.fetch("problems")
      previous = previous.reject { |id, _status| id.start_with?("disk.") } unless @disk # turned off is not resolved
      checked = report.findings.map(&:id)
      hidden = report.findings.flat_map(&:unchecked)
      hidden << "storage.size" if problems.key?("storage.unknown_sources")
      hidden.push("storage.size", "storage.unknown_sources") if problems.key?("storage.inventory")
      hidden << "disk." if @disk && receipt["disk"].nil?
      hidden << "workspaces." if checked.none? { |id| id.start_with?("workspaces.") } # only a scan looks at them
      hidden << "disk.reclaimable" if problems.key?("disk.preview") || (receipt["disk"] || {}).fetch("unknown_sizes", 0).positive?
      still_open = previous.select { |id, _status| !checked.include?(id) && id.start_with?(*hidden) }
      current = still_open.merge(problems)
      receipt.merge("problems" => current, "changes" => changes_between(previous, current))
    end

    def problems_in(report, storage, disk)
      problems = report.findings.select { |finding| PROBLEM_RANKS.key?(finding.status) }
                       .map { |finding| [finding.id, finding.status] }.to_h
      if disk
        problems["disk.preview"] = "unknown" if disk.fetch("status") == "unknown"
        problems["disk.reclaimable"] = "warn" if disk.fetch("reclaimable_bytes", 0) >= DISK_WARNING_BYTES
      end
      return problems unless storage

      problems["storage.size"] = "warn" if storage.fetch("status") == "warning"
      problems["storage.inventory"] = "unknown" unless storage.key?("unknown_sources")
      problems["storage.unknown_sources"] = "unknown" if storage.fetch("unknown_sources", 0).positive?
      problems
    end

    # A problem that eases, such as from fail to warn, is still open and is in none of the lists.
    def changes_between(previous, current)
      common = current.keys & previous.keys
      {
        "new" => (current.keys - previous.keys).sort,
        "worsened" => common.select { |id| PROBLEM_RANKS.fetch(current[id]) > PROBLEM_RANKS.fetch(previous[id]) }.sort,
        "resolved" => (previous.keys - current.keys).sort
      }
    end

    def notify_new_problems(receipt)
      changes = receipt["changes"] || {}
      news = { "New" => "new", "Worse" => "worsened" }.map do |label, key|
        ids = changes.fetch(key, [])
        "#{label}: #{ids.join(", ")}." unless ids.empty?
      end.compact
      notify("#{news.join(" ")} Run ai-env-optimizer report.") unless news.empty?
    end

    def notify(message)
      @notifier.call(message)
    rescue StandardError
      nil # the receipt is the record; a missing desktop session must not fail the run
    end

    def base_receipt(time)
      {
        "schema_version" => 1,
        "product" => "ai-env-optimizer",
        "compatibility" => { "legacy_names" => ["ai-optimizer"] },
        "generated_at" => time.utc.iso8601
      }
    end

    def storage_summary
      summary = @storage.call.summary
      allocated = nonnegative_integer(summary, "allocated_bytes")
      unknown = nonnegative_integer(summary, "unknown_sources")
      status = if allocated > @warning_bytes
                 "warning"
               else
                 unknown.positive? ? "unknown" : "healthy"
               end
      {
        "status" => status,
        "allocated_bytes" => allocated,
        "protected_bytes" => nonnegative_integer(summary, "protected_bytes"),
        "reclaimable_bytes" => nonnegative_integer(summary, "reclaimable_bytes"),
        "unknown_sources" => unknown
      }
    rescue StandardError
      { "status" => "unknown" } # the findings of the other checks are still worth keeping
    end

    # The preview takes minutes at launchd's low priority, so a complete one is kept for a week.
    def disk_summary(previous, time)
      if previous && previous["status"] == "complete"
        age = time - Time.iso8601(previous.fetch("checked_at"))
        return previous if age.between?(0, DISK_PREVIEW_SECONDS)
      end
      preview = @disk.call
      { "status" => "complete", "items" => preview.fetch("items"),
        "reclaimable_bytes" => preview.fetch("reclaimable_bytes"), "unknown_sizes" => preview.fetch("unknown_sizes"), "checked_at" => time.getutc.iso8601 }
    rescue DiskCleanup::Busy
      previous # somebody is using disk right now; the next evening tries again
    rescue StandardError
      { "status" => "unknown", "checked_at" => time.getutc.iso8601 }
    end

    def nonnegative_integer(summary, key)
      value = summary.fetch(key)
      raise InternalError, "invalid storage summary" unless value.is_a?(Integer) && value >= 0

      value
    end

    def reports_dir
      File.join(data_dir, "reports")
    end

    def history_dir
      File.join(reports_dir, "history")
    end

    # The receipt that the next completed run is compared with stays, however old it is.
    def remove_expired(time)
      kept = self.class.last_completed_entry(data_dir, time).first
      oldest = self.class.history_name(time - (HISTORY_DAYS * 86_400))
      self.class.remove_history(data_dir) { |names| names.select { |name| name < oldest && name != kept } }
    rescue SystemCallError
      nil # the next run tries again
    end

    def write_receipt(receipt)
      write_json(File.join(reports_dir, "latest-run.json"), receipt)
    end

    def write_json(target, receipt)
      directory = File.dirname(target)
      raise OwnershipError, "reports directory must not be a symlink" if File.symlink?(reports_dir) || File.symlink?(directory)

      FileUtils.mkdir_p(directory, mode: 0o700)
      raise OwnershipError, "receipt path must not be a symlink" if File.symlink?(target)

      TemporaryFile.replace(target, JSON.pretty_generate(receipt) + "\n", 0o600)
    end
  end
end
