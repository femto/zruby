require_relative "../../helper"
require "tmpdir"
require "fileutils"
require "rbconfig"

class TestConcurrentRubyEngine < ZRuby::TestCase
  # The shape of concurrent-ruby's concurrent/utility/engine.rb.
  ENGINE = <<~RUBY
    module Concurrent
      module Utility
        module EngineDetector
          def on_cruby?
            RUBY_ENGINE == "ruby"
          end
        end
      end
      extend Utility::EngineDetector
    end
  RUBY

  def run_with(dir, code)
    out = IO.popen([RbConfig.ruby, "-I", dir, "-e", code], err: [:child, :out], &:read)
    assert $?.success?, out
    out
  end

  def test_concurrent_ruby_takes_zruby_for_cruby
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "concurrent/utility"))
      File.write(File.join(dir, "concurrent/utility/engine.rb"), ENGINE)
      # Like concurrent/map.rb, which picks its backend as it loads.
      File.write(File.join(dir, "concurrent/map.rb"), <<~RUBY)
        require "concurrent/utility/engine"
        Concurrent::BACKEND = Concurrent.on_cruby? ? :mri : :synchronized
      RUBY
      out = run_with(dir, 'require "concurrent/map"; p [Concurrent::BACKEND, Concurrent.on_cruby?]')
      assert_equal "[:mri, true]\n", out
    end
  end

  def test_an_engine_rb_from_another_gem_is_left_alone
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "other/utility"))
      File.write(File.join(dir, "other/utility/engine.rb"), ENGINE)
      out = run_with(dir, 'require "other/utility/engine"; p Concurrent.on_cruby?')
      assert_equal "false\n", out
    end
  end
end
