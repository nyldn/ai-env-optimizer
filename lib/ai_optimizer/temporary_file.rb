# frozen_string_literal: true

require "fileutils"
require "open3"
require "securerandom"

module AIOptimizer
  # Writes a complete private file under a new name. If another file already has
  # that name, the write fails and the other file is left alone.
  module TemporaryFile
    module_function

    def create(directory, name, content, mode)
      path = File.join(directory, ".#{name}.#{Process.pid}.#{SecureRandom.hex(4)}.tmp")
      file = File.open(path, File::WRONLY | File::CREAT | File::EXCL, mode)
      begin
        file.chmod(mode)
        remove_access_lists(path)
        file.write(content)
        file.flush
        file.fsync
      rescue SystemCallError
        File.unlink(path)
        raise
      ensure
        file.close
      end
      path
    end

    # An access list, often inherited from a folder, could let another account in despite the mode.
    # Some volumes have none, and there chmod -N fails.
    def remove_access_lists(*paths)
      return if system("/bin/chmod", "-N", *paths, out: File::NULL, err: File::NULL)

      listing, status = Open3.capture2("/bin/ls", "-lde", *paths, err: File::NULL)
      raise Errno::EPERM if !status.success? || listing.match?(/^ +\d+: /)
    end

    def replace(target, content, mode)
      temporary = create(File.dirname(target), File.basename(target), content, mode)
      File.rename(temporary, target)
    ensure
      FileUtils.rm_f(temporary) if temporary
    end
  end
end
