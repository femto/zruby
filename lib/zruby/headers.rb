# frozen_string_literal: true

module ZRuby
  module Headers
    def self.configure_rbconfig
      hdrdir = RbConfig::CONFIG["rubyhdrdir"]
      return hdrdir if hdrdir && File.exist?(File.join(hdrdir, "ruby/ruby.h"))

      dir = EmbeddedFiles.extract("headers")
      %w[rubyhdrdir rubyarchhdrdir hdrdir].each do |key|
        RbConfig::CONFIG[key] = dir.dup
        RbConfig::MAKEFILE_CONFIG[key] = dir.dup
      end
      dir
    end
  end
end
