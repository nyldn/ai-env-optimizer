# frozen_string_literal: true

require "fileutils"
require "json"
require "time"

module AIOptimizer
  class Maintenance
    RECEIPT_KEYS = %w[schema_version product compatibility generated_at status exit_code summary storage].freeze
    RECEIPT_EXIT_CODES = { "passed" => 0, "failed" => 1, "unknown" => 3, "skipped_outside_window" => 0 }.freeze
    STORAGE_KEYS = %w[allocated_bytes protected_bytes reclaimable_bytes unknown_sources].freeze

    attr_reader :data_dir

    # Returns the last receipt, or nil if there is none. Only a receipt this product
    # could have written is returned, so the report can never repeat other content.
    def self.latest_receipt(data_dir)
      reports = File.join(data_dir, "reports")
      path = File.join(reports, "latest-run.json")
      return nil unless StorageWalk.present?(path)
      if [data_dir, reports, path].any? { |item| File.symlink?(item) } || !File.file?(path)
        raise OwnershipError, "latest report must not be behind a symlink"
      end

      receipt = JSON.parse(File.binread(path))
      raise InternalError, "latest report is invalid" unless valid_receipt?(receipt)

      receipt
    rescue JSON::ParserError
      raise InternalError, "latest report is invalid"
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
        counts?(storage.reject { |key, _value| key == "status" }, STORAGE_KEYS)
    end
    private_class_method :valid_receipt?

    def self.counts?(value, keys)
      value.is_a?(Hash) && (value.keys - keys).empty? && value.values.all? { |count| count.is_a?(Integer) && count >= 0 }
    end
    private_class_method :counts?

    def initialize(data_dir:, clock: -> { Time.now }, doctor: nil, storage: nil,
                   warning_bytes: Config::DEFAULT_STORAGE_WARNING_BYTES)
      @data_dir = File.expand_path(data_dir)
      @clock = clock
      @doctor = doctor
      @storage = storage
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
      receipt
    rescue StandardError
      time ||= Time.now
      receipt = base_receipt(time).merge(
        "status" => "unknown",
        "exit_code" => 3,
        "summary" => {}
      )
      write_receipt(receipt)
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
      @storage ? receipt.merge("storage" => storage_summary) : receipt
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
    end

    def nonnegative_integer(summary, key)
      value = summary.fetch(key)
      raise InternalError, "invalid storage summary" unless value.is_a?(Integer) && value >= 0

      value
    end

    def write_receipt(receipt)
      reports_dir = File.join(data_dir, "reports")
      raise OwnershipError, "reports directory must not be a symlink" if File.symlink?(reports_dir)

      FileUtils.mkdir_p(reports_dir, mode: 0o700)
      target = File.join(reports_dir, "latest-run.json")
      raise OwnershipError, "receipt path must not be a symlink" if File.symlink?(target)

      TemporaryFile.replace(target, JSON.pretty_generate(receipt) + "\n", 0o600)
    end
  end
end
