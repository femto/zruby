# frozen_string_literal: true

module ZRuby
  module PTY
    # The descriptors of the master and the slave, and the slave's path.
    #: (bool) -> [Integer, Integer, String]
    def self.open private
      Primitive.rb_pty_open(private)
    end

    # Starts a program with `slave` as its controlling terminal and its stdio.
    #: (Array, Hash, IO) -> Integer
    def self.spawn args, opts, slave
      __run_command(args, true, opts, :spawn, slave.fileno)
    end
  end
end
