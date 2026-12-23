# frozen_string_literal: true

module ZRuby
  # What mkmf's link tests run in a child zruby (`TRY_LINK` in rbconfig.rb).
  module MkMf
    # Exits with whether the conftest library at ARGV[0] loads with every symbol
    # bound. An extension links with `-undefined dynamic_lookup`, so the link alone
    # passes for any function at all; binding it here, against this executable's C
    # API and the libraries it names, is what tells `have_func` the truth.
    # @frozen
    #: () -> bot
    def self.check_load
      err = Primitive.rb_dlopen_now_error(ARGV.fetch(0))
      $stderr.puts err if err
      exit err.nil?
    end
  end
end
