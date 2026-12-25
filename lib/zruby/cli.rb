# frozen_string_literal: true

require "rubygems"

module ZRuby
  # The `install`, `add` and `exec` subcommands.
  module CLI
    EXEC_USAGE = <<~TEXT
      Usage: zruby exec [--no-gemfile] COMMAND [ARGS]

      Runs an executable from the gems in the Gemfile, or from any installed gem
      when there is no Gemfile. `gem` and `bundle` never load the Gemfile's gems.

          --no-gemfile  Ignore the Gemfile and use the installed gems.
    TEXT

    RUBY_SHEBANG = %r{\A#!\s*(?:\S*/)?(?:env\s+)?(?:\S*/)?z?ruby(?:\s|\z)}n

    class << self
      # The arguments that started this process, so Bundler can restart it.
      attr_reader :command_line

      def start
        @command_line = ARGV.dup.freeze
        case ARGV.shift
        when "install"
          # Only a leading name means `gem install`: an option's value can look like one.
          if ARGV.empty? || ARGV.first.start_with?("-")
            run_bundle "install"
          else
            run_gem "install"
          end
        when "add" then run_bundle "add"
        when "exec" then run_exec
        end
      end

      private

      def run_exec
        use_gemfile = true
        while ARGV.first&.start_with?("-")
          case option = ARGV.shift
          when "--no-gemfile" then use_gemfile = false
          when "--" then break
          when "-h", "--help"
            puts EXEC_USAGE
            return
          else
            abort "zruby: unknown option for exec: #{option}\n\n#{EXEC_USAGE}"
          end
        end
        abort EXEC_USAGE if ARGV.empty?

        leave_bundle if !use_gemfile && defined?(::Bundler)

        case name = ARGV.shift
        when "gem" then run_gem
        when "bundle", "bundler" then run_bundle
        else
          bundled = use_gemfile && setup_bundle
          if (file = gem_executable(name, bundled))
            run_file file
          else
            run_command name, bundled
          end
        end
      end

      def run_gem *args
        ARGV.unshift(*args)
        $0 = "gem"
        require "rubygems/gem_runner"
        Gem::GemRunner.new.run ARGV.clone
      end

      def run_bundle *args
        ARGV.unshift(*args)
        # RubyGems looks at `$0` and ARGV to pick the Bundler version.
        $0 = "bundle"
        if (version = shift_version)
          ENV["BUNDLER_VERSION"] = version
          return run_file(Gem.activate_bin_path("bundler", "bundle", version))
        end
        run_file Gem.activate_bin_path("bundler", "bundle")
      end

      # Returns whether there is a Gemfile.
      def setup_bundle
        require "rubygems/bundler_settings"
        return false unless Gem::BundlerSettings.gemfile_path

        # The Bundler the lockfile asks for, when it's installed.
        Gem.activate_bin_path("bundler", "bundle") unless defined?(::Bundler)
        require "bundler/setup"
        !!::Bundler::SharedHelpers.in_bundle?
      end

      # Starts over without the bundle a parent process put in the environment.
      def leave_bundle
        ::Bundler.with_unbundled_env { Kernel.exec(RbConfig.ruby, *command_line) }
      end

      # Prefers the gem called `name` when several have the executable.
      def gem_executable name, bundled
        has_exe = ->(spec) { spec.executables.include?(name) }
        if bundled
          specs = Gem.loaded_specs
          spec = specs[name] if specs[name]&.then(&has_exe)
          spec ||= specs.each_value.find(&has_exe)
          spec&.bin_file(name)
        else
          spec = Gem::Specification.find_all_by_name(name).find(&has_exe) || Gem::Specification.find(&has_exe)
          Gem.activate_bin_path(spec.name, name, shift_version || spec.version) if spec
        end
      end

      # Takes a leading `_1.2.3_`, which picks a version as it does in RubyGems' binstubs.
      def shift_version
        version = ARGV.first&.[](/\A_(.*)_\z/, 1)
        return unless version && Gem::Version.correct?(version)

        ARGV.shift
        version
      end

      def run_command name, bundled
        Kernel.exec(RbConfig.ruby, *ARGV) if name == "ruby" || name == "zruby"

        unless (file = find_command(name))
          warn "zruby: command not found: #{name}"
          warn "No gem in #{ENV["BUNDLE_GEMFILE"]} provides it. `zruby exec --no-gemfile` uses the installed gems." if bundled
          exit 127
        end
        unless File.executable?(file)
          warn "zruby: not executable: #{name}"
          exit 126
        end
        return run_file(file) if head(file).match?(RUBY_SHEBANG)

        Kernel.exec([file, name], *ARGV)
      end

      def find_command name
        return (File.expand_path(name) if File.file?(name)) if name.include?("/")

        ENV["PATH"].to_s.split(File::PATH_SEPARATOR).each do |dir|
          file = File.join(dir.empty? ? "." : dir, name)
          next unless File.file?(file) && File.executable?(file)
          # No gem we can use has `name`, so this one's gem is missing or another Ruby's.
          next if head(file).include?("This file was generated by RubyGems")

          return File.expand_path(file)
        end
        nil
      end

      def head file
        File.readable?(file) && File.binread(file, 512) || ""
      end

      def run_file file
        $0 = file
        Kernel.load file
      end
    end
  end
end
