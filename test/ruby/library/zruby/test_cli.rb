# frozen_string_literal: true

require_relative "../../helper"
require "fileutils"
require "rbconfig"
require "tmpdir"

class TestCLI < ZRuby::TestCase
  # Yields a directory and a lambda that runs `zruby` in it, away from the user's
  # own gems and configuration, and returns its output and exit status.
  def with_zruby
    Dir.mktmpdir "zruby-cli" do |dir|
      dir = File.realpath(dir)
      env = ENV.keys.grep(/\A(BUNDLE|GEM|RUBY)/).to_h { |key| [key, nil] }
      env.update(
        "HOME" => dir,
        "XDG_CACHE_HOME" => File.join(dir, "cache"),
        "XDG_DATA_HOME" => File.join(dir, "data"),
        "PATH" => "/usr/bin:/bin"
      )
      app = File.join(dir, "app")
      Dir.mkdir app
      yield app, ->(*args, chdir: app) {
        out = IO.popen(env, [RbConfig.ruby, *args], chdir: chdir, err: [:child, :out], &:read)
        [out, $?.exitstatus]
      }
    end
  end

  def write path, content, mode = 0o644
    FileUtils.mkdir_p File.dirname(path)
    File.write path, content
    File.chmod mode, path
  end

  # A gem whose `hello` executable prints the version, its arguments, and whether it is `$0`.
  def write_gem dir, version
    write File.join(dir, "exe/hello"), <<~RUBY, 0o755
      #!/usr/bin/env ruby
      p [#{version.inspect}, ARGV, __FILE__ == $0]
    RUBY
    write File.join(dir, "hello.gemspec"), <<~RUBY
      Gem::Specification.new do |s|
        s.name = "hello"
        s.version = #{version.inspect}
        s.summary = "hello"
        s.authors = ["me"]
        s.files = ["exe/hello"]
        s.bindir = "exe"
        s.executables = ["hello"]
      end
    RUBY
  end

  def test_exec_runs_gem_and_bundle
    with_zruby do |app, zruby|
      assert_equal ["#{Gem::VERSION}\n", 0], zruby.("exec", "gem", "--version")
      write File.join(app, "Gemfile"), "gem \"not_installed\"\n"
      assert_equal ["#{Gem::VERSION}\n", 0], zruby.("exec", "gem", "--version")
    end
  end

  def test_install_and_exec
    with_zruby do |app, zruby|
      gem_dir = File.join(File.dirname(app), "hello-2.0")
      write_gem gem_dir, "2.0"
      out, status = zruby.("exec", "gem", "build", "hello.gemspec", chdir: gem_dir)
      assert_equal 0, status, out
      out, status = zruby.("install", File.join(gem_dir, "hello-2.0.gem"), "--local", "--no-document")
      assert_equal 0, status, out
      gem_home = File.join(File.dirname(app), "data/gem/zruby", RbConfig::CONFIG["ruby_version"])
      assert File.file?(File.join(gem_home, "gems/hello-2.0/exe/hello"))
      assert File.file?(File.join(gem_home, "bin/hello"))
      assert_equal ["[\"2.0\", [\"-v\", \"a b\"], true]\n", 0], zruby.("exec", "hello", "-v", "a b")

      assert_equal ["[\"2.0\", [\"a\"], true]\n", 0], zruby.("exec", "hello", "_2.0_", "a")
      out, status = zruby.("exec", "hello", "_3.0_")
      assert_equal 1, status
      assert out.include?("can't find gem hello (= 3.0)"), out

      write_gem File.join(app, "hello"), "1.0"
      write File.join(app, "Gemfile"), "gem \"hello\", path: \"hello\"\n"
      out, status = zruby.("install", "--local")
      assert_equal 0, status, out
      assert File.file?(File.join(app, "Gemfile.lock"))

      sub = File.join(app, "sub")
      Dir.mkdir sub
      assert_equal ["[\"1.0\", [], true]\n", 0], zruby.("exec", "hello", chdir: sub)
      assert_equal ["[\"2.0\", [], true]\n", 0], zruby.("exec", "--no-gemfile", "hello")
      assert_equal ["[\"2.0\", [], true]\n", 0],
        zruby.("exec", "ruby", "-e", "exec RbConfig.ruby, 'exec', '--no-gemfile', 'hello'")

      write File.join(app, "Gemfile"), ""
      out, status = zruby.("exec", "hello")
      assert_equal 127, status
      assert out.include?("command not found: hello"), out
    end
  end

  def test_embedded_gems_satisfy_a_gemfile
    version = Gem::Specification.find_by_name("base64").version.to_s
    with_zruby do |app, zruby|
      write File.join(app, "Gemfile"), "gem \"base64\", #{version.inspect}\n"
      out, status = zruby.("install", "--local")
      assert_equal 0, status, out
      code = "require 'base64'; puts Base64.strict_encode64('hi')"
      assert_equal ["aGk=\n", 0], zruby.("exec", "ruby", "-e", code)
    end
  end

  def test_exec_falls_back_to_path
    with_zruby do |app, zruby|
      assert_equal ["a b|-v|", 0], zruby.("exec", "printf", "%s|", "a b", "-v")
      write File.join(app, "bin/tool"), "#!/usr/bin/env ruby\nputs RUBY_ENGINE\nexit 3\n", 0o755
      assert_equal ["zruby\n", 3], zruby.("exec", "bin/tool")
      File.chmod 0o644, File.join(app, "bin/tool")
      assert_equal ["zruby: not executable: bin/tool\n", 126], zruby.("exec", "bin/tool")
      assert_equal ["zruby: command not found: nosuchcommand\n", 127], zruby.("exec", "nosuchcommand")
    end
  end

  def test_exec_bundle_takes_a_version
    with_zruby do |_, zruby|
      version = Gem::Specification.find_by_name("bundler").version
      assert_equal ["#{version}\n", 0], zruby.("exec", "bundle", "_#{version}_", "--version")
      out, status = zruby.("exec", "bundle", "_1.0.0_", "--version")
      assert_equal 1, status
      assert out.include?("can't find gem bundler (= 1.0.0)"), out
    end
  end

  def test_default_gem_home
    with_zruby do |app, zruby|
      code = <<~RUBY
        require "rubygems"
        home = ->(env) do
          ENV.update env
          Gem.clear_paths
          Gem.instance_variable_set :@user_home, nil
          Gem.dir
        end
        p home.("HOME" => "/nonexistent", "XDG_DATA_HOME" => "/data") == Gem.user_dir
        p Gem.user_dir.start_with?("/data/gem/")
        p home.("HOME" => "/nonexistent", "XDG_DATA_HOME" => "") == Gem.default_dir
        p home.("HOME" => #{app.inspect}).start_with?(#{File.join(app, ".local/share/gem/").inspect})
        p home.("GEM_HOME" => "/gems")
      RUBY
      assert_equal ["true\ntrue\ntrue\ntrue\n\"/gems\"\n", 0], zruby.("-e", code)
    end
  end

  def test_exec_options
    with_zruby do |_, zruby|
      out, status = zruby.("exec", "--help")
      assert_equal 0, status
      assert out.start_with?("Usage: zruby exec"), out
      out, status = zruby.("exec", "--nope", "gem")
      assert_equal 1, status
      assert out.start_with?("zruby: unknown option for exec: --nope"), out
    end
  end

  def test_restarting_bundler_repeats_the_subcommand
    code = <<~RUBY
      require "zruby/cli"
      require "bundler"
      ARGV.replace %w[exec --help]
      ZRuby::CLI.start
      def Kernel.exec(*args) = p(args.drop(1))
      Bundler.self_manager.send :restart_with, "1.0"
    RUBY
    with_zruby do |_, zruby|
      out, status = zruby.("-e", code)
      assert_equal 0, status, out
      assert_equal [RbConfig.ruby, "exec", "--help"].inspect, out.lines.last.chomp
    end
  end
end
