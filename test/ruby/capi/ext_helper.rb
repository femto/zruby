# frozen_string_literal: true

require "tmpdir"
require "rbconfig"

module ZRuby
  # Builds a one-file C extension in a temp dir and runs a script that requires it.
  module ExtHelper
    def run_with_extension(name, c_source, script)
      # Only the script is worth stressing: mkmf and the temp dir's cleanup take minutes.
      stress = GC.stress
      GC.stress = false
      Dir.mktmpdir("zruby-#{name}") do |dir|
        File.write(File.join(dir, "#{name}.c"), c_source)
        File.write(File.join(dir, "extconf.rb"), %(require "mkmf"\ncreate_makefile(#{name.dump})\n))
        extconf = 'GC.stress = false; load "./extconf.rb"'
        env = { "XDG_CACHE_HOME" => File.join(dir, "cache") }
        out = IO.popen(env, [RbConfig.ruby, "run", "-e", extconf], chdir: dir, err: [:child, :out], &:read)
        assert $?.success?, "extconf.rb failed: #{out}"
        out = IO.popen(env, [RbConfig::CONFIG["MAKE"] || "make"], chdir: dir, err: [:child, :out], &:read)
        assert $?.success?, "make failed: #{out}"
        res = IO.popen(env, [RbConfig.ruby, "run", "-I#{dir}", "-r#{name}", "-e", script], err: [:child, :out], &:read)
        assert $?.success?, "running the extension failed: #{res}"
        res
      end
    ensure
      GC.stress = stress
    end
  end
end
