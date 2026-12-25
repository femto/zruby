# frozen_string_literal: true

module Gem
  module ZRubyEmbedded
    EMPTY_ARRAY = [].freeze

    module EmbeddedFiles
      def to_fullpath path
        return unless activated?

        @paths_map ||= {}
        return @paths_map[path] if @paths_map.key?(path)

        base = default_gem? ? RbConfig::CONFIG["rubylibdir"] : full_require_paths.first
        Gem.suffixes.each do |suf|
          rel = "#{path}#{suf}"
          if @embedded_files.key?(rel)
            return @paths_map[path] = "#{base}/#{rel}"
          end
        end
        @paths_map[path] = nil
      end

      def matches_for_glob glob
        base = default_gem? ? RbConfig::CONFIG["rubylibdir"] : full_require_paths.first
        flags = File::FNM_PATHNAME | File::FNM_EXTGLOB
        @embedded_files.each_key.filter_map do |rel|
          File.join(base, rel) if File.fnmatch?(glob, rel, flags)
        end
      end

      # Bundler reinstalls a gem whose directory doesn't exist.
      def installation_missing?
        false
      end

      private

      def have_file? file, suffixes
        suffixes.any? { |suf| @embedded_files.key?("#{file}#{suf}") }
      end
    end

    class EmbeddedStub < Gem::BasicSpecification
      include EmbeddedFiles

      attr_reader :name, :version, :full_name, :base_dir, :gems_dir

      def initialize entry, base_dir, gems_dir, default_gem
        super()
        @name = entry[0]
        @version = Gem::Version.new(entry[1])
        @require_paths = entry[2]
        @deps = entry[3]
        @embedded_files = entry[4]
        @executables = entry[5]
        @full_name = "#{@name}-#{@version}"
        @base_dir = base_dir
        @gems_dir = gems_dir
        @default_gem = default_gem
        @spec = nil
        spec_dir = default_gem ? Gem.default_specifications_dir : File.join(base_dir, "specifications")
        self.loaded_from = File.join(spec_dir, "#{@full_name}.gemspec")
      end

      def activated?
        !loaded_spec.nil?
      end

      def default_gem?
        @default_gem
      end

      def platform
        Gem::Platform::RUBY
      end

      def content_address
        nil
      end

      def extensions
        EMPTY_ARRAY
      end

      def missing_extensions?
        false
      end

      def build_extensions
        nil
      end

      def raw_require_paths
        @require_paths
      end

      def valid?
        true
      end

      def stubbed?
        true
      end

      def spec
        # Bundler activates a wrapper around this stub, which calls this for the real spec.
        loaded = loaded_spec
        Gem::Specification === loaded ? loaded : (@spec ||= build_spec)
      end
      alias_method :to_spec, :spec

      def == other
        self.class === other &&
          name == other.name &&
          version == other.version &&
          platform == other.platform &&
          content_address == other.content_address
      end
      alias_method :eql?, :==

      def hash
        [name, version, platform, content_address].hash
      end

      def <=> other
        sort_obj <=> other.sort_obj
      end

      def sort_obj
        [name, version, Gem::Platform.sort_priority(platform)]
      end

      private

      def loaded_spec
        s = Gem.loaded_specs[@name]
        return unless s && s.version == @version && s.default_gem? == @default_gem

        s
      end

      def build_spec
        spec = Gem::Specification.new do |s|
          s.name = @name
          s.version = @version
          s.platform = Gem::Platform::RUBY
          s.summary = ""
          s.require_paths = @require_paths.dup
          s.bindir = "exe"
          s.executables = @executables.dup
          s.files = @embedded_files.keys.map { |f| "lib/#{f}" }
          @deps.each { |dep| s.add_runtime_dependency dep }
        end
        spec.loaded_from = loaded_from
        spec.instance_variable_set(:@embedded_files, @embedded_files)
        spec.extend(EmbeddedFiles)
        spec
      end
    end

    def self.load_table
      require_relative "zruby_gems" unless defined?(BUNDLED_GEMS)
    end

    def self.bundled_stubs
      load_table
      base_dir = Gem.default_dir
      gems_dir = File.join(base_dir, "gems")
      BUNDLED_GEMS.map { |entry| EmbeddedStub.new(entry, base_dir, gems_dir, false) }
    end

    def self.default_stubs
      load_table
      base_dir = Gem.default_dir
      gems_dir = File.join(base_dir, "gems")
      DEFAULT_GEMS.map { |entry| EmbeddedStub.new(entry, base_dir, gems_dir, true) }
    end

    module SpecificationRecordExtension
      def installed_stubs pattern
        stubs = super
        if @dirs.include?(File.join(Gem.default_dir, "specifications"))
          ZRubyEmbedded.bundled_stubs.each do |stub|
            next unless File.fnmatch?(pattern, "#{stub.full_name}.gemspec")
            next if stubs.any? { |s| s.full_name == stub.full_name && s.base_dir == stub.base_dir }

            stubs << stub
          end
        end
        stubs
      end
    end

    module SpecificationClassExtension
      def default_stubs pattern = "*.gemspec"
        stubs = super
        ZRubyEmbedded.default_stubs.each do |stub|
          next unless File.fnmatch?(pattern, "#{stub.full_name}.gemspec")
          next if stubs.any? { |s| s.full_name == stub.full_name }

          stubs << stub
        end
        stubs
      end
    end

    # Installs to the user's data directory, so gems don't depend on where the
    # binary is or whether that's writable.
    module PathSupportExtension
      def initialize env
        super
        return if env["GEM_HOME"]
        return unless Gem.xdg_data_home || File.exist?(Gem.user_home)

        @home = normalize_home_dir(Gem.user_dir)
        # The embedded gems are in `default_dir`.
        @path = split_gem_path(env["GEM_PATH"], @home) | [expand(Gem.default_dir)]
      end
    end
  end

  # An empty variable counts as unset.
  def self.xdg_data_home
    dir = ENV["XDG_DATA_HOME"]
    dir unless dir.nil? || dir.empty?
  end

  def self.data_home
    @data_home ||= xdg_data_home || File.join(user_home, ".local", "share")
  end

  # Only the XDG location, even if there is a ~/.gem.
  def self.user_dir
    File.join(data_home, "gem", ruby_engine, RbConfig::CONFIG["ruby_version"])
  end
end

Gem::PathSupport.prepend(Gem::ZRubyEmbedded::PathSupportExtension)
Gem::SpecificationRecord.prepend(Gem::ZRubyEmbedded::SpecificationRecordExtension)
Gem::Specification.singleton_class.prepend(Gem::ZRubyEmbedded::SpecificationClassExtension)
