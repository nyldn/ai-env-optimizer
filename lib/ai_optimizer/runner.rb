# frozen_string_literal: true

require "open3"
require "timeout"

module AIOptimizer
  CommandResult = Struct.new(:command, :status, :stdout, :stderr, :timed_out, :duration, :incomplete) do
    def success?
      status == 0 && !timed_out
    end

    def to_h
      {
        command: command,
        status: status,
        timed_out: timed_out,
        duration: duration
      }
    end
  end

  class CommandRunner
    MAX_CAPTURE_BYTES = 1_048_576
    PIPE_GRACE_SECONDS = 1

    # Commands are started with PATH set to path, so that a script finds its interpreter there too.
    # Relative entries mean the current folder, and nothing from there may run.
    def initialize(home: Dir.home, path: nil)
      @home = File.expand_path(home)
      absolute = path.to_s.split(File::PATH_SEPARATOR).map { |entry| entry.sub(%r{\A~(?=/)}, @home) }.select { |entry| entry.start_with?("/") }
      absolute = %w[/usr/bin /bin] if absolute.empty? # an empty PATH would also mean the current folder
      @environment = path ? { "PATH" => absolute.join(File::PATH_SEPARATOR) } : {}
    end

    def run(argv, timeout: 10, env: {})
      raise ArgumentError, "command must be a non-empty argument array" unless argv.is_a?(Array) && !argv.empty?

      started = monotonic_time
      stdout_text = ""
      stderr_text = ""
      status = nil
      timed_out = false
      incomplete = false

      Open3.popen3(@environment.merge(env), *argv, pgroup: true) do |stdin, stdout, stderr, wait_thread|
        stdin.close
        readers = [drain(stdout), drain(stderr)]
        begin
          Timeout.timeout(timeout) { status = wait_thread.value.exitstatus }
        rescue Timeout::Error
          timed_out = true
          terminate_process_group(wait_thread.pid)
          status = 124
        ensure
          # A surviving descendant can hold a pipe open after the command exits.
          stdout_text, stderr_text = readers.map do |thread, buffer|
            unless thread.join(PIPE_GRACE_SECONDS)
              incomplete = true
              thread.kill
            end
            incomplete = true if thread[:truncated]
            buffer.dup.force_encoding(Encoding::UTF_8).scrub("?")
          end
        end
      end

      CommandResult.new(
        File.basename(argv.first.to_s),
        status,
        Redactor.scrub(stdout_text, home: @home, limit: MAX_CAPTURE_BYTES),
        Redactor.scrub(stderr_text, home: @home, limit: MAX_CAPTURE_BYTES),
        timed_out,
        (monotonic_time - started).round(3),
        incomplete
      )
    rescue SystemCallError => error
      CommandResult.new(
        File.basename(argv.first.to_s),
        127,
        "",
        Redactor.scrub(error.message, home: @home),
        false,
        (monotonic_time - started).round(3)
      )
    end

    private

    def drain(io)
      buffer = String.new
      thread = Thread.new do
        loop do
          chunk = io.readpartial(16_384)
          room = MAX_CAPTURE_BYTES - buffer.bytesize
          Thread.current[:truncated] = true if chunk.bytesize > room
          buffer << chunk.byteslice(0, room)
        end
      rescue IOError, SystemCallError
        nil # end of output
      end
      [thread, buffer]
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def terminate_process_group(pid)
      Process.kill("TERM", -pid)
      sleep 0.02
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH
      nil
    ensure
      begin
        Process.wait(pid)
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end
    end
  end
end
