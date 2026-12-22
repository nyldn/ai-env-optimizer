# frozen_string_literal: true

module AIOptimizer
  # Find.find hides directories it cannot list. This visits everything it can and
  # then raises, and ignores only entries that live tools delete during the walk.
  module StorageWalk
    module_function

    def each(root, skip: {})
      pending = [root]
      failure = nil
      until pending.empty?
        path = pending.pop
        begin
          stat = File.lstat(path)
          # Compared by identity because names can differ in letter case on a Mac volume.
          next if skip.key?([stat.dev, stat.ino])

          children = stat.directory? ? Dir.children(path) : []
        rescue Errno::ENOENT
          next
        rescue SystemCallError => error
          failure = error
          next
        end
        yield path, stat
        children.each { |name| pending << File.join(path, name) }
      end
      raise failure if failure
    end

    def identities(paths)
      paths.each_with_object({}) do |path, found|
        stat = File.lstat(path)
        found[[stat.dev, stat.ino]] = true
      rescue SystemCallError
        nil
      end
    end

    # Unlike File.exist?, this does not call an unreachable path absent.
    def present?(path)
      File.lstat(path)
      true
    rescue Errno::ENOENT, Errno::ENOTDIR
      false
    end
  end
end
