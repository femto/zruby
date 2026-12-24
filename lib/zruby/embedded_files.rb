# frozen_string_literal: true

module ZRuby
  # Files compiled into the binary that something needs to find on disk: C headers
  # for mkmf, Bundler's templates. Each set is extracted to a cache on first use.
  module EmbeddedFiles
    # name => [digest, {relative path => content}], filled in by the generated
    # zruby/embedded_files/<name>.rb.
    SETS = {}

    # The directory holding the files of the set `name`.
    def self.extract name
      ::Kernel.require "zruby/embedded_files/#{name}"
      digest, files = SETS.fetch(name)
      last_err = nil
      cache_roots.each do |root|
        return extract_into(root, "#{name}-#{RUBY_REVISION}-#{digest}", files)
      rescue Errno::EACCES, Errno::EROFS, Errno::ENOENT => e
        last_err = e
      end
      raise last_err
    end

    def self.cache_roots
      roots = []
      if (xdg = ENV["XDG_CACHE_HOME"]) && !xdg.empty?
        roots << File.join(xdg, "zruby")
      elsif (home = ENV["HOME"]) && !home.empty?
        roots << File.join(home, ".cache", "zruby")
      end
      ::Kernel.require "tmpdir"
      roots << File.join(Dir.tmpdir, "zruby-#{Process.uid}")
      roots.uniq
    end
    private_class_method :cache_roots

    def self.safe_dir? path
      st = File.lstat(path)
      st.directory? && st.owned? && (st.mode & 0o022) == 0
    rescue Errno::ENOENT
      false
    end
    private_class_method :safe_dir?

    def self.extract_into root, dirname, files
      dir = File.join(root, dirname)
      sentinel = File.join(dir, files.first[0])
      if File.symlink?(root) || File.exist?(root)
        raise Errno::EACCES, "unsafe cache directory: #{root}" unless safe_dir?(root)
      end
      return dir if File.exist?(sentinel) && safe_dir?(dir)

      ::Kernel.require "fileutils"
      FileUtils.mkdir_p(root, mode: 0o700)
      raise Errno::EACCES, "unsafe cache directory: #{root}" unless safe_dir?(root)
      staging = "#{dir}.tmp.#{Process.pid}"
      FileUtils.rm_rf(staging)
      begin
        files.each do |rel, content|
          dst = File.join(staging, rel)
          FileUtils.mkdir_p(File.dirname(dst), mode: 0o700)
          File.binwrite(dst, content)
        end
        File.chmod(0o700, staging)
        begin
          File.rename(staging, dir)
        rescue Errno::EEXIST, Errno::ENOTEMPTY, Errno::EACCES
          raise unless File.exist?(sentinel) && safe_dir?(dir)
        end
      ensure
        FileUtils.rm_rf(staging) if File.exist?(staging)
      end
      dir
    end
    private_class_method :extract_into
  end
end
