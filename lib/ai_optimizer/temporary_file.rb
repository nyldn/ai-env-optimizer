# frozen_string_literal: true

require "fileutils"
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
        # An access list inherited from the folder could let another account read the file.
        raise Errno::EPERM unless system("/bin/chmod", "-N", path)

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

    def replace(target, content, mode)
      temporary = create(File.dirname(target), File.basename(target), content, mode)
      File.rename(temporary, target)
    ensure
      FileUtils.rm_f(temporary) if temporary
    end
  end
end
