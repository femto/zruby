# frozen_string_literal: true

module ZRuby
  module Syslog
    VERSION = "0.4.0"

    module Option
      LOG_PID = 0x01
      LOG_CONS = 0x02
      LOG_ODELAY = 0x04
      LOG_NDELAY = 0x08
      LOG_NOWAIT = 0x10
      LOG_PERROR = 0x20
    end

    module Facility
      LOG_KERN = 0 << 3
      LOG_USER = 1 << 3
      LOG_MAIL = 2 << 3
      LOG_DAEMON = 3 << 3
      LOG_AUTH = 4 << 3
      LOG_SYSLOG = 5 << 3
      LOG_LPR = 6 << 3
      LOG_NEWS = 7 << 3
      LOG_UUCP = 8 << 3
      LOG_CRON = 9 << 3
      LOG_AUTHPRIV = 10 << 3
      LOG_FTP = 11 << 3
      LOG_LOCAL0 = 16 << 3
      LOG_LOCAL1 = 17 << 3
      LOG_LOCAL2 = 18 << 3
      LOG_LOCAL3 = 19 << 3
      LOG_LOCAL4 = 20 << 3
      LOG_LOCAL5 = 21 << 3
      LOG_LOCAL6 = 22 << 3
      LOG_LOCAL7 = 23 << 3
    end

    module Level
      LOG_EMERG = 0
      LOG_ALERT = 1
      LOG_CRIT = 2
      LOG_ERR = 3
      LOG_WARNING = 4
      LOG_NOTICE = 5
      LOG_INFO = 6
      LOG_DEBUG = 7
    end

    module Macros
      #: (Module) -> void
      def self.included target
        target.extend(Macros)
      end

      #: (untyped) -> Integer
      def LOG_MASK priority
        1 << (Syslog.__coerce_int(priority) & 31)
      end

      #: (untyped) -> Integer
      def LOG_UPTO priority
        (1 << ((Syslog.__coerce_int(priority) + 1) & 31)) - 1
      end
    end

    module Constants
      #: (Module) -> void
      def self.included target
        target.extend(Macros)
      end

      include Option
      include Facility
      include Level
      include Macros
    end

    include Constants

    # [ident, options, facility, mask] while the log is open. The methods below
    # are also mixed in to other objects, so they reach it through the module.
    @state = nil

    class << self
      #: () -> Array[untyped]?
      def __state
        @state
      end

      #: (Array[untyped]?) -> Array[untyped]?
      def __state= state
        @state = state
      end

      # Converts an argument to the range of a C int.
      #: (untyped) -> Integer
      def __coerce_int val
        int = Primitive.coerce_to(val, :long)
        raise RangeError, "integer #{int} too big to convert to 'int'" if int > 0x7fffffff
        raise RangeError, "integer #{int} too small to convert to 'int'" if int < -0x80000000
        int
      end

      #: (Integer, Array[untyped]) -> void
      def __write priority, args
        raise ArgumentError, "no log message supplied" if args.empty?
        raise RuntimeError, "must open syslog before write" unless @state
        Primitive.rb_syslog_write(priority, ::Kernel.format(*args))
      end

      #: () -> String
      def inspect
        return "<#Syslog: opened=false>" unless @state
        ident, options, facility, mask = @state
        "<#Syslog: opened=true, ident=\"#{ident}\", options=#{options}, facility=#{facility}, mask=#{mask}>"
      end
    end

    #: (?untyped, ?untyped, ?untyped) ?{ (untyped) -> untyped } -> untyped
    def open ident = nil, options = nil, facility = nil
      raise RuntimeError, "syslog already open" if Syslog.__state

      ident = Primitive.coerce_to(ident.nil? ? $0 : ident, :str)
      raise ArgumentError, "string contains null byte" if ident.include?("\0")
      ident = ident.dup.freeze
      options = options.nil? ? Option::LOG_PID | Option::LOG_CONS : Syslog.__coerce_int(options)
      facility = facility.nil? ? Facility::LOG_USER : Syslog.__coerce_int(facility)

      # Assigned first because it raises outside the main Ractor.
      Syslog.__state = [ident, options, facility, 0].freeze
      Primitive.rb_syslog_open(ident, options, facility)
      mask = Primitive.rb_syslog_setlogmask(0)
      Primitive.rb_syslog_setlogmask(mask)
      Syslog.__state = [ident, options, facility, mask].freeze

      if block_given?
        begin
          yield self
        ensure
          Syslog.close
        end
      end
      self
    end
    module_function :open

    #: (?untyped, ?untyped, ?untyped) ?{ (untyped) -> untyped } -> untyped
    def reopen ident = nil, options = nil, facility = nil, &block
      Syslog.close
      open(ident, options, facility, &block)
    end
    alias open! reopen
    module_function :reopen, :open!

    #: () -> bool
    def opened?
      !Syslog.__state.nil?
    end
    module_function :opened?

    #: () -> String?
    def ident
      Syslog.__state&.at(0)
    end
    module_function :ident

    #: () -> Integer?
    def options
      Syslog.__state&.at(1)
    end
    module_function :options

    #: () -> Integer?
    def facility
      Syslog.__state&.at(2)
    end
    module_function :facility

    #: () -> Integer?
    def mask
      Syslog.__state&.at(3)
    end
    module_function :mask

    #: (untyped) -> untyped
    def mask= mask
      state = Syslog.__state
      raise RuntimeError, "must open syslog before setting log mask" unless state
      value = Syslog.__coerce_int(mask)
      Syslog.__state = [state[0], state[1], state[2], value].freeze
      Primitive.rb_syslog_setlogmask(value)
      mask
    end
    module_function :mask=

    #: () -> nil
    def close
      raise RuntimeError, "syslog not opened" unless Syslog.__state
      Syslog.__state = nil
      Primitive.rb_syslog_close
    end
    module_function :close

    #: () -> untyped
    def instance
      self
    end
    module_function :instance

    #: (untyped, untyped, *untyped) -> untyped
    def log priority, format, *args
      raise TypeError, "type mismatch: #{priority.class} given" unless Primitive.rb_builtin_is_fixnum(priority)
      Syslog.__write(Syslog.__coerce_int(priority), [format, *args])
      self
    end
    module_function :log

    #: (*untyped) -> untyped
    def emerg *args
      Syslog.__write(Level::LOG_EMERG, args)
      self
    end
    module_function :emerg

    #: (*untyped) -> untyped
    def alert *args
      Syslog.__write(Level::LOG_ALERT, args)
      self
    end
    module_function :alert

    #: (*untyped) -> untyped
    def crit *args
      Syslog.__write(Level::LOG_CRIT, args)
      self
    end
    module_function :crit

    #: (*untyped) -> untyped
    def err *args
      Syslog.__write(Level::LOG_ERR, args)
      self
    end
    module_function :err

    #: (*untyped) -> untyped
    def warning *args
      Syslog.__write(Level::LOG_WARNING, args)
      self
    end
    module_function :warning

    #: (*untyped) -> untyped
    def notice *args
      Syslog.__write(Level::LOG_NOTICE, args)
      self
    end
    module_function :notice

    #: (*untyped) -> untyped
    def info *args
      Syslog.__write(Level::LOG_INFO, args)
      self
    end
    module_function :info

    #: (*untyped) -> untyped
    def debug *args
      Syslog.__write(Level::LOG_DEBUG, args)
      self
    end
    module_function :debug
  end
end
