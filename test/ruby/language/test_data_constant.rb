# frozen_string_literal: true

require "tempfile"
require_relative "../helper"

class TestDataConstant < ZRuby::TestCase
  def run_script path, input
    IO.popen([RbConfig.ruby, path], "r+b") do |io|
      io.write input
      io.close_write
      io.read
    end
  end

  def test_script_on_stdin
    script = "p DATA.equal?(STDIN), DATA.lineno, DATA.read\n__END__\nhi\nthere\n"
    assert_equal "true\n2\n\"hi\\nthere\\n\"\n", run_script("-", script)
  end

  def test_script_from_a_pipe
    # Linux can't reopen the socket that "r+" gives the child.
    IO.pipe do |r, w|
      w.write "p DATA.class, DATA.read\n__END__\nhi\n"
      w.close
      assert_equal "File\n\"hi\\n\"\n", IO.popen([RbConfig.ruby, "/dev/fd/0"], in: r, &:read)
    end
  end

  def test_offset_is_into_the_untranscoded_source
    Tempfile.create(["data", ".rb"]) do |f|
      f.binmode
      f.write "# encoding: Shift_JIS\nx = \"\x82\xa0\"\np DATA.read\n__END__\nhi\n".b
      f.close
      assert_equal "\"hi\\n\"\n", run_script(f.path, "")
    end
  end
end
