class Time
  include Comparable

  STR_UTC = "UTC"
  STRFTIME_DAYS = %w[Sunday Monday Tuesday Wednesday Thursday Friday Saturday].freeze
  STRFTIME_MONTHS = %w[January February March April May June July August September October November December].freeze
  COMPAT_COMMON_YEARS = [
    [2017, 2018, 2019, 2014, 2015, 2010, 2011].freeze,
    [2015, 2010, 2011, 2017, 2018, 2019, 2014].freeze,
    [2015, 2010, 2011, 2017, 2018, 2019, 2014].freeze,
    [2018, 2019, 2014, 2015, 2010, 2011, 2017].freeze,
    [2016, 2017, 2018, 2019, 2014, 2015, 2010].freeze,
    [2014, 2015, 2010, 2011, 2017, 2018, 2019].freeze,
    [2018, 2019, 2014, 2015, 2010, 2011, 2017].freeze,
    [2010, 2011, 2017, 2018, 2019, 2014, 2015].freeze,
    [2019, 2014, 2015, 2010, 2011, 2017, 2018].freeze,
    [2017, 2018, 2019, 2014, 2015, 2010, 2011].freeze,
    [2015, 2010, 2011, 2017, 2018, 2019, 2014].freeze,
    [2019, 2014, 2015, 2010, 2011, 2017, 2018].freeze,
  ].freeze
  COMPAT_LEAP_FEB_YEARS = [2032, 2016, 2028, 2012, 2024, 2008, 2020].freeze
  private_constant :STR_UTC, :STRFTIME_DAYS, :STRFTIME_MONTHS, :COMPAT_COMMON_YEARS, :COMPAT_LEAP_FEB_YEARS

  # @frozen
  #: (*untyped, **untyped) -> void
  def initialize *args, **opts
    has_in = opts.key?(:in)
    in_zone = opts[:in]
    has_prec = opts.key?(:precision)
    prec = has_prec ? opts[:precision] : 9
    opts.each_key do |k|
      next if k == :in || k == :precision
      raise ArgumentError, "unknown keyword: #{k.inspect}"
    end

    if args.empty?
      ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      sec, rem = ns.divmod(1_000_000_000)
      init_epoch sec, rem, :local, nil, nil, false
      apply_zone_to_instant(in_zone) unless in_zone.nil?
      freeze_unless_subclass
      return
    end

    if args.size == 1 && (args[0].is_a?(String) || (!args[0].is_a?(Integer) && !args[0].respond_to?(:to_int) && args[0].respond_to?(:to_str)))
      str = args[0].is_a?(String) ? args[0] : args[0].to_str
      raise TypeError, "can't convert #{args[0].class} to String" unless str.is_a?(String)
      init_from_string str, in_zone, prec
      freeze_unless_subclass
      return
    end

    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..7)" if args.size > 7

    if args.size == 7
      if has_in && !in_zone.nil?
        raise ArgumentError, "timezone argument given as positional and keyword arguments"
      end
      zone_arg = args[6]
      cal_args = args[0, 6]
    else
      zone_arg = has_in ? in_zone : nil
      cal_args = args
    end

    init_from_calendar cal_args, zone_arg, false, nil
    freeze_unless_subclass
  end

  # @frozen
  #: (**untyped) -> Time
  def self.now **opts
    opts.each_key do |k|
      next if k == :in
      raise ArgumentError, "unknown keyword: #{k.inspect}"
    end
    t = allocate
    ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
    sec, rem = ns.divmod(1_000_000_000)
    Primitive.send(t, :init_epoch, sec, rem, :local, nil, nil, false)
    in_zone = opts[:in]
    Primitive.send(t, :apply_zone_to_instant, in_zone) unless in_zone.nil?
    t.freeze if Primitive.rb_obj_class(t).equal?(Time)
    t
  end

  #: (untyped, ?untyped, ?untyped, ?in: untyped) -> Time
  def self.at *args, **opts
    has_in = opts.key?(:in)
    in_zone = opts[:in]
    opts.each_key do |k|
      next if k == :in
      raise ArgumentError, "unknown keyword: #{k.inspect}"
    end

    argc = args.size
    if argc < 1 || argc > 3
      raise ArgumentError, "wrong number of arguments (given #{argc}, expected 1..3)"
    end

    time_arg = args[0]
    if argc == 1 && time_arg.is_a?(Time)
      t = allocate
      Primitive.send(t, :copy_time_state, time_arg)
      Primitive.send(t, :apply_zone_to_instant, in_zone) if has_in && !in_zone.nil?
      t.freeze if Primitive.rb_obj_class(t).equal?(Time)
      return t
    end

    raise TypeError, "can't convert Time into an exact number" if time_arg.is_a?(Time)

    exact = Time.send(:num_exact, time_arg)
    if argc >= 2
      sub_arg = args[1]
      sub_exact = Time.send(:num_exact, sub_arg)
      unit = argc == 3 ? args[2] : :usec
      scale = case unit
      when :nanosecond, :nsec then 1_000_000_000
      when :microsecond, :usec then 1_000_000
      when :millisecond then 1_000
      else
        raise ArgumentError, "unexpected unit: #{unit.inspect}"
      end
      exact = exact + Rational(sub_exact, scale)
    end

    sec, subsec = Time.send(:split_exact, exact)
    t = allocate
    Primitive.send(t, :init_epoch, sec, subsec, :local, nil, nil, false)
    Primitive.send(t, :apply_zone_to_instant, in_zone) if has_in && !in_zone.nil?
    t.freeze if Primitive.rb_obj_class(t).equal?(Time)
    t
  end

  # @frozen
  #: (*untyped) -> Time
  def self.utc *args
    t = allocate
    Primitive.send(t, :init_from_calendar_legacy, args, true)
    t.freeze if Primitive.rb_obj_class(t).equal?(Time)
    t
  end

  # @frozen
  #: (*untyped) -> Time
  def self.local *args
    t = allocate
    Primitive.send(t, :init_from_calendar_legacy, args, false)
    t.freeze if Primitive.rb_obj_class(t).equal?(Time)
    t
  end

  class << self
    alias gm utc
    alias mktime local

    private

    # @frozen
    #: (untyped) -> Time
    def _load str
      t = allocate
      Primitive.send(t, :marshal_load_into, str)
      t.freeze if Primitive.rb_obj_class(t).equal?(Time)
      t
    end

    # @frozen
    #: (untyped) -> (Integer | Rational)
    def num_exact v
      return v if v.is_a?(Integer)
      if v.is_a?(Rational)
        return v.denominator == 1 ? v.numerator : v
      end
      if v.nil? || v.is_a?(String)
        raise TypeError, "can't convert #{v.nil? ? 'nil' : v.class} into an exact number"
      end
      if v.is_a?(Float)
        return v.to_r
      end
      if v.respond_to?(:to_r)
        if v.respond_to?(:to_int)
          r = v.to_r
          return r if r.is_a?(Integer)
          if r.is_a?(Rational)
            return r.denominator == 1 ? r.numerator : r
          end
        end
        raise TypeError, "can't convert #{v.class} into an exact number"
      elsif v.respond_to?(:to_int)
        i = v.to_int
        return i if i.is_a?(Integer)
      end
      raise TypeError, "can't convert #{v.class} into an exact number"
    end

    # @frozen
    #: (Integer | Rational) -> [Integer, Integer | Rational]
    def split_exact val
      if val.is_a?(Integer)
        [val, 0]
      else
        s = val.floor
        rem = val - s
        rem = 0 if rem == 0
        [s, rem]
      end
    end

    # @frozen
    #: (Integer, Integer, Integer) -> Integer
    def days_from_civil y, m, d
      y -= 1 if m <= 2
      era = y / 400
      yoe = y - era * 400
      doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
      doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
      era * 146097 + doe - 719468
    end

    # Inverse of `days_from_civil`: returns `[year, mon, mday, wday, yday0]`.
    # @frozen
    #: (Integer) -> Array[Integer]
    def civil_from_days days
      z = days + 719468
      era = z / 146097
      doe = z - era * 146097
      yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
      y = yoe + era * 400
      doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
      mp = (5 * doy + 2) / 153
      d = doy - (153 * mp + 2) / 5 + 1
      m = mp < 10 ? mp + 3 : mp - 9
      y += 1 if m <= 2
      wday = (days + 4) % 7
      jan1 = days_from_civil(y, 1, 1)
      yday0 = days - jan1
      [y, m, d, wday, yday0]
    end

    # Builds the 11-element calendar array for a wall-clock second `wall_sec`.
    # @frozen
    #: (Integer, Integer | Rational, Integer, untyped) -> Array[untyped]
    def fields_from_wall wall_sec, off, isdst, zone
      days, rem = wall_sec.divmod(86400)
      hour, rem = rem.divmod(3600)
      min, sec = rem.divmod(60)
      y, m, d, wday, yday0 = civil_from_days(days)
      [y, m, d, hour, min, sec, off, wday, yday0, isdst, zone].freeze
    end

    # Local calendar fields for epoch `sec`, falling back to Gregorian-equivalent year
    # outside libc's `time_t` range.
    # @frozen
    #: (Integer) -> Array[untyped]
    def local_fields_for sec
      f = Primitive.rb_time_fields(sec, false)
      return f unless f.nil?

      days, rem = sec.divmod(86400)
      hour, rem = rem.divmod(3600)
      min, s = rem.divmod(60)
      y, m, d, = civil_from_days(days)

      if y < 1916
        ref = Primitive.rb_time_fields(-2147483648, false) || Primitive.rb_time_fields(0, false)
        off = ref ? ref[6] : 0
        isdst = ref ? ref[9] : 0
        zone = ref ? ref[10] : STR_UTC
      else
        leap = (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
        first_wday = (days_from_civil(y, m, 1) + 4) % 7
        compat_y = (m == 2 && leap) ? COMPAT_LEAP_FEB_YEARS[first_wday] : COMPAT_COMMON_YEARS[m - 1][first_wday]
        compat_sec = days_from_civil(compat_y, m, d) * 86400 + hour * 3600 + min * 60 + s
        ref = Primitive.rb_time_fields(compat_sec, false) || Primitive.rb_time_fields(0, false)
        off = ref ? ref[6] : 0
        isdst = ref ? ref[9] : 0
        zone = ref ? ref[10] : STR_UTC
      end

      fields_from_wall(sec + off, off, isdst, zone)
    end

    # Finds epoch second whose local wall-clock matches `(y, m, d, hour, min, sec)`.
    # `isdst_hint`: true (DST), false (standard), or nil (auto).
    # Returns `[epoch_sec, fields]`.
    # @frozen
    #: (Integer, Integer, Integer, Integer, Integer, Integer, bool?) -> [Integer, Array[untyped]]
    def find_local_epoch y, m, d, hour, min, sec, isdst_hint
      t_wall = days_from_civil(y, m, d) * 86400 + hour * 3600 + min * 60 + sec

      # Probe the offsets a day before and after to catch DST transitions (fall-back &
      # spring-forward). `t_wall` is the wall time read as UTC, so a probe has to
      # clear the zone's own offset, up to 14 hours, to land on the near side.
      f_before = local_fields_for(t_wall - 86400)
      f_after = local_fields_for(t_wall + 86400)
      off_before = f_before[6]
      off_after = f_after[6]

      if off_before == off_after
        cand = t_wall - off_before
        f = local_fields_for(cand)
        return [cand, f] if f[6] == off_before
        # Rare multi-transition day: refine with reported offset.
        cand2 = t_wall - f[6]
        return [cand2, local_fields_for(cand2)]
      end

      # DST transition nearby: check both candidates.
      cand1 = t_wall - off_before
      f1 = local_fields_for(cand1)
      match1 = (f1[0] == y && f1[1] == m && f1[2] == d && f1[3] == hour && f1[4] == min && f1[5] == sec)

      cand2 = t_wall - off_after
      f2 = local_fields_for(cand2)
      match2 = (f2[0] == y && f2[1] == m && f2[2] == d && f2[3] == hour && f2[4] == min && f2[5] == sec)

      if match1 && match2
        if isdst_hint == true
          return f1[9] == 1 ? [cand1, f1] : [cand2, f2]
        elsif isdst_hint == false
          return f1[9] == 0 ? [cand1, f1] : [cand2, f2]
        else
          # A wall time the clocks pass twice: the later instant, in standard time,
          # as Ruby picks.
          return cand1 >= cand2 ? [cand1, f1] : [cand2, f2]
        end
      elsif match1
        return [cand1, f1]
      elsif match2
        return [cand2, f2]
      else
        # Non-existent local time (spring-forward gap): use pre-transition offset.
        return [cand1, f1]
      end
    end

    # @frozen
    #: (untyped) -> Integer
    def coerce_int_str arg
      if arg.is_a?(Integer)
        arg
      elsif arg.is_a?(String)
        parse_base10_int arg
      elsif arg.respond_to?(:to_str)
        s = arg.to_str
        raise TypeError, "can't convert #{arg.class} to String" unless s.is_a?(String)
        parse_base10_int s
      elsif arg.respond_to?(:to_int)
        i = arg.to_int
        raise TypeError, "can't convert #{arg.class} to Integer" unless i.is_a?(Integer)
        i
      else
        raise TypeError, "no implicit conversion of #{arg.class} into Integer"
      end
    end

    # @frozen
    #: (String) -> Integer
    def parse_base10_int s
      Integer(s, 10)
    end

    # @frozen
    #: (untyped) -> Integer
    def parse_month mon
      if mon.nil?
        1
      elsif mon.is_a?(Integer)
        mon
      elsif mon.is_a?(String)
        parse_month_str mon
      elsif mon.respond_to?(:to_str)
        s = mon.to_str
        raise TypeError, "can't convert #{mon.class} to String" unless s.is_a?(String)
        parse_month_str s
      elsif mon.respond_to?(:to_int)
        i = mon.to_int
        raise TypeError, "can't convert #{mon.class} to Integer" unless i.is_a?(Integer)
        i
      else
        raise TypeError, "no implicit conversion of #{mon.class} into Integer"
      end
    end

    # @frozen
    #: (String) -> Integer
    def parse_month_str mon
      case mon.downcase
      when "jan" then 1
      when "feb" then 2
      when "mar" then 3
      when "apr" then 4
      when "may" then 5
      when "jun" then 6
      when "jul" then 7
      when "aug" then 8
      when "sep" then 9
      when "oct" then 10
      when "nov" then 11
      when "dec" then 12
      else Integer(mon, 10)
      end
    end

    # @frozen
    #: (Integer, Integer) -> Integer
    def to_bits val, bits
      raise ArgumentError, "argument out of range" if val < 0 || val >= (1 << bits)
      val
    end

    # Parses a utc_offset argument: returns `:utc`, Integer/Rational offset,
    # or `nil` when `arg` is a String that does not match an offset format.
    # Raises TypeError for non-String non-exact-numeric objects.
    # @frozen
    #: (untyped) -> (Symbol | Integer | Rational | nil)
    def parse_utc_offset_arg arg
      return arg if arg.is_a?(Integer)

      str = if arg.is_a?(String)
        arg
      elsif arg.respond_to?(:to_str)
        s = arg.to_str
        raise TypeError, "can't convert #{arg.class} to String" unless s.is_a?(String)
        s
      end

      unless str.nil?
        return nil unless str.encoding.ascii_compatible?
        len = str.bytesize
        case len
        when 1
          b = str.getbyte(0)
          return :utc if b == 90 # Z
          if b >= 65 && b <= 73 # A..I
            return (b - 64) * 3600
          elsif b >= 75 && b <= 77 # K..M
            return (b - 65) * 3600
          elsif b >= 78 && b <= 89 # N..Y
            return (77 - b) * 3600
          else
            return nil
          end
        when 3
          return :utc if str.casecmp?("UTC")
          min_pos = nil
          sec_pos = nil
        when 5
          min_pos = 3
          sec_pos = nil
        when 6
          return nil unless str.getbyte(3) == 58 # :
          min_pos = 4
          sec_pos = nil
        when 7
          min_pos = 3
          sec_pos = 5
        when 9
          return nil unless str.getbyte(3) == 58 && str.getbyte(6) == 58 # : :
          min_pos = 4
          sec_pos = 7
        else
          return nil
        end

        sign = str.getbyte(0)
        return nil unless sign == 43 || sign == 45 # + or -
        h = two_ascii_digits(str, 1)
        return nil if h.nil?
        n = h * 3600
        if min_pos
          m = two_ascii_digits(str, min_pos)
          return nil if m.nil? || m > 59
          n += m * 60
        end
        if sec_pos
          s = two_ascii_digits(str, sec_pos)
          return nil if s.nil? || s > 59
          n += s
        end
        if sign == 45 # -
          return :utc if n == 0
          n = -n
        end
        return n
      end

      num_exact arg
    end

    # @frozen
    #: (String, Integer) -> Integer?
    def two_ascii_digits str, pos
      b0 = str.getbyte(pos)
      b1 = str.getbyte(pos + 1)
      return nil if b0.nil? || b1.nil?
      return nil if b0 < 48 || b0 > 57 || b1 < 48 || b1 > 57
      (b0 - 48) * 10 + (b1 - 48)
    end

    # @frozen
    #: (Integer | Rational) -> void
    def validate_utc_offset off
      if off <= -86400 || off >= 86400
        raise ArgumentError, "utc_offset out of range"
      end
    end

    # @frozen
    #: (untyped) -> bot
    def raise_invalid_utc_offset arg
      raise ArgumentError, "\"+HH:MM\", \"-HH:MM\", \"UTC\" or \"A\"..\"I\",\"K\"..\"Z\" expected for utc_offset: #{arg}"
    end
  end

  # @frozen
  #: () -> Integer
  def to_i
    Primitive.rb_getiv(self, :__time_sec__)
  end
  alias tv_sec to_i

  # @frozen
  #: () -> Float
  def to_f
    sec = Primitive.rb_getiv(self, :__time_sec__)
    sub = subsec_exact
    sub == 0 ? sec.to_f : (sec + sub).to_f
  end

  # @frozen
  #: () -> Rational
  def to_r
    sec = Primitive.rb_getiv(self, :__time_sec__)
    sub = subsec_exact
    sub == 0 ? Rational(sec, 1) : sec + sub
  end

  # @frozen
  #: () -> (Integer | Rational)
  def subsec
    subsec_exact
  end

  # @frozen
  #: () -> Integer
  def nsec
    subsec_digits 9
  end
  alias tv_nsec nsec

  # @frozen
  #: () -> Integer
  def usec
    subsec_digits 6
  end
  alias tv_usec usec

  # @frozen
  #: () -> Integer
  def year
    fields[0]
  end

  # @frozen
  #: () -> Integer
  def month
    fields[1]
  end
  alias mon month

  # @frozen
  #: () -> Integer
  def day
    fields[2]
  end
  alias mday day

  # @frozen
  #: () -> Integer
  def hour
    fields[3]
  end

  # @frozen
  #: () -> Integer
  def min
    fields[4]
  end

  # @frozen
  #: () -> Integer
  def sec
    fields[5]
  end

  # @frozen
  #: () -> Integer
  def wday
    fields[7]
  end

  # @frozen
  #: () -> Integer
  def yday
    fields[8] + 1
  end

  # @frozen
  #: () -> bool
  def sunday?
    wday == 0
  end

  # @frozen
  #: () -> bool
  def monday?
    wday == 1
  end

  # @frozen
  #: () -> bool
  def tuesday?
    wday == 2
  end

  # @frozen
  #: () -> bool
  def wednesday?
    wday == 3
  end

  # @frozen
  #: () -> bool
  def thursday?
    wday == 4
  end

  # @frozen
  #: () -> bool
  def friday?
    wday == 5
  end

  # @frozen
  #: () -> bool
  def saturday?
    wday == 6
  end

  # @frozen
  #: () -> bool
  def dst?
    mode = Primitive.rb_getiv(self, :__time_mode__)
    return false if mode == :utc || mode == :fixoff
    return Primitive.rb_getiv(self, :__time_isdst__) unless Primitive.rb_getiv(self, :__time_offset__).nil?
    fields[9] == 1
  end
  alias isdst dst?

  # Returns a UTC Time, or `self` when already UTC. A Time is always frozen, but an
  # instance of a subclass needn't be, and one that isn't is converted in place.
  # @frozen
  #: () -> Time
  def utc
    return self if utc?
    return new_in_utc if frozen?
    copy_time_state new_in_utc
    self
  end
  alias gmtime utc

  # A UTC copy, leaving this Time's zone alone.
  # @frozen
  #: () -> Time
  def getutc
    new_in_utc
  end
  alias getgm getutc

  # Returns a Time in the local zone or given offset/timezone. Converts `self` in place
  # when it isn't frozen, as `utc` does.
  # @frozen
  #: (?untyped) -> Time
  def localtime utc_offset = nil
    return self if utc_offset.nil? && Primitive.rb_getiv(self, :__time_mode__) == :local
    return new_in_zone(utc_offset) if frozen?
    copy_time_state new_in_zone(utc_offset)
    self
  end

  # @frozen
  #: (?untyped) -> Time
  def getlocal utc_offset = nil
    new_in_zone utc_offset
  end

  # @frozen
  #: () -> bool
  def utc?
    Primitive.rb_getiv(self, :__time_mode__) == :utc
  end
  alias gmt? utc?

  # @frozen
  #: () -> (Integer | Rational)
  def utc_offset
    off = Primitive.rb_getiv(self, :__time_offset__)
    off.nil? ? fields[6] : off
  end
  alias gmt_offset utc_offset
  alias gmtoff utc_offset

  # @frozen
  #: () -> untyped
  def zone
    mode = Primitive.rb_getiv(self, :__time_mode__)
    return STR_UTC if mode == :utc
    return Primitive.rb_getiv(self, :__time_zone__) if mode == :fixoff || mode == :zone
    return Primitive.rb_getiv(self, :__time_zone__) unless Primitive.rb_getiv(self, :__time_offset__).nil?
    fields[10]
  end

  # @frozen
  #: () -> Array[untyped]
  def to_a
    f = fields
    [f[5], f[4], f[3], f[2], f[1], f[0], f[7], f[8] + 1, f[9] == 1, zone]
  end

  # @frozen
  #: () -> String
  def asctime
    f = fields
    format("%s %s %2d %02d:%02d:%02d %d",
      STRFTIME_DAYS[f[7]][0, 3],
      STRFTIME_MONTHS[f[1] - 1][0, 3],
      f[2], f[3], f[4], f[5], f[0])
  end
  alias ctime asctime

  # @frozen
  #: (?untyped) -> String
  def iso8601 fraction_digits = 0
    fd = fraction_digits.is_a?(Integer) ? fraction_digits : Primitive.coerce_to(fraction_digits, :int)
    f = fields
    y = f[0]
    ys = y < 0 ? format("-%04d", -y) : format("%04d", y)
    s = format("%s-%02d-%02dT%02d:%02d:%02d", ys, f[1], f[2], f[3], f[4], f[5])
    if fd > 0
      digits = subsec_digits(fd).to_s
      s << "." << "0" * (fd - digits.bytesize) << digits
    end
    if utc?
      s << "Z"
    else
      off = utc_offset.round
      sign = off < 0 ? "-" : "+"
      off = off.abs
      s << format("%s%02d:%02d", sign, off / 3600, off % 3600 / 60)
    end
    s
  end
  alias xmlschema iso8601

  # @frozen
  #: (untyped) -> Hash[Symbol, untyped]
  def deconstruct_keys keys
    if keys.nil?
      f = fields
      return {
        year: f[0],
        month: f[1],
        day: f[2],
        yday: f[8] + 1,
        wday: f[7],
        hour: f[3],
        min: f[4],
        sec: f[5],
        subsec: subsec_exact,
        dst: dst?,
        zone: zone,
      }
    end
    unless keys.is_a?(Array)
      raise TypeError, "wrong argument type #{keys.class} (expected Array or nil)"
    end
    f = fields
    res = {}
    keys.each do |k|
      case k
      when :year then res[:year] = f[0]
      when :month then res[:month] = f[1]
      when :day then res[:day] = f[2]
      when :yday then res[:yday] = f[8] + 1
      when :wday then res[:wday] = f[7]
      when :hour then res[:hour] = f[3]
      when :min then res[:min] = f[4]
      when :sec then res[:sec] = f[5]
      when :subsec then res[:subsec] = subsec_exact
      when :dst then res[:dst] = dst?
      when :zone then res[:zone] = zone
      end
    end
    res
  end

  # @frozen
  #: (untyped) -> String
  def strftime format
    format = Primitive.coerce_to(format, :str)
    enc = format.encoding
    raise ArgumentError, "format should have ASCII compatible encoding" unless enc.ascii_compatible?
    if format.empty?
      warn "strftime called with empty format string" if $VERBOSE
      return String.new.force_encoding(enc)
    end
    out = String.new(encoding: enc)
    raise ArgumentError, "invalid format: #{format}" unless strftime_into(out, format, fields, format)
    out
  end

  # @frozen
  #: () -> String
  def to_s
    f = fields
    y = f[0]
    ys = y < 0 ? format("-%04d", -y) : format("%04d", y)
    format("%s-%02d-%02d %02d:%02d:%02d", ys, f[1], f[2], f[3], f[4], f[5]) + zone_suffix(f[6], false)
  end

  # `to_s` with the sub-second part, trailing zeros dropped.
  # @frozen
  #: () -> String
  def inspect
    f = fields
    y = f[0]
    ys = y < 0 ? format("-%04d", -y) : format("%04d", y)
    s = format("%s-%02d-%02d %02d:%02d:%02d", ys, f[1], f[2], f[3], f[4], f[5])
    sub = Primitive.rb_getiv(self, :__time_subsec__)
    if !sub.is_a?(Integer)
      s << " " << sub.to_s
    elsif sub != 0
      s << "." << format("%09d", sub).sub(/0+\z/, "")
    end
    s << zone_suffix(f[6], true)
  end

  # @frozen
  #: (?Integer) -> Time
  def round ndigits = 0
    nd = ndigits.is_a?(Integer) ? ndigits : Primitive.coerce_to(ndigits, :int)
    exact = to_r.round(nd)
    derived_time exact
  end

  # @frozen
  #: (?Integer) -> Time
  def floor ndigits = 0
    nd = ndigits.is_a?(Integer) ? ndigits : Primitive.coerce_to(ndigits, :int)
    exact = to_r.floor(nd)
    derived_time exact
  end

  # @frozen
  #: (?Integer) -> Time
  def ceil ndigits = 0
    nd = ndigits.is_a?(Integer) ? ndigits : Primitive.coerce_to(ndigits, :int)
    exact = to_r.ceil(nd)
    derived_time exact
  end

  #: (Time) -> Float
  #: (untyped) -> Time
  def - other
    if other.is_a?(Time)
      dsec = Primitive.rb_getiv(self, :__time_sec__) - Primitive.rb_getiv(other, :__time_sec__)
      dsub = subsec_exact - Primitive.send(other, :subsec_exact)
      return dsub == 0 ? dsec.to_f : (dsec + dsub).to_f
    end
    delta = Time.send(:num_exact, other)
    sec = Primitive.rb_getiv(self, :__time_sec__)
    sub = subsec_exact
    derived_time((sub == 0 ? sec : sec + sub) - delta)
  end

  #: (untyped) -> Time
  def + other
    raise TypeError, "time + time?" if other.is_a?(Time)
    delta = Time.send(:num_exact, other)
    sec = Primitive.rb_getiv(self, :__time_sec__)
    sub = subsec_exact
    derived_time((sub == 0 ? sec : sec + sub) + delta)
  end

  #: (untyped) -> Integer?
  def <=> other
    if other.is_a?(Time)
      c = Primitive.rb_getiv(self, :__time_sec__) <=> Primitive.rb_getiv(other, :__time_sec__)
      return c unless c == 0
      a = Primitive.rb_getiv(self, :__time_subsec__)
      b = Primitive.rb_getiv(other, :__time_subsec__)
      return a <=> b if a.is_a?(Integer) && b.is_a?(Integer)
      return subsec_exact <=> Primitive.send(other, :subsec_exact)
    end
    return nil unless Primitive.rb_recursion_push(:<=>, self, other)
    begin
      r = other <=> self
      return nil if r.nil?
      return -1 if r > 0
      return 1 if r < 0
      0
    rescue NoMethodError
      nil
    ensure
      Primitive.rb_recursion_pop(:<=>, self, other)
    end
  end

  #: (untyped) -> bool
  def eql? other
    other.is_a?(Time) &&
      Primitive.rb_getiv(self, :__time_sec__) == Primitive.rb_getiv(other, :__time_sec__) &&
      Primitive.rb_getiv(self, :__time_subsec__) == Primitive.rb_getiv(other, :__time_subsec__)
  end

  # @frozen
  #: () -> Integer
  def hash
    sec = Primitive.rb_getiv(self, :__time_sec__)
    sub = Primitive.rb_getiv(self, :__time_subsec__)
    sub == 0 ? sec.hash : [sec, sub].hash
  end

  protected

  # @frozen
  #: () -> Integer
  def epoch_ns
    Primitive.rb_getiv(self, :__time_sec__) * 1_000_000_000 + nsec
  end

  private

  # @frozen
  #: (Integer) -> Integer
  def epoch_ns= ns
    sec, rem = ns.divmod(1_000_000_000)
    init_epoch sec, rem, :local, nil, nil, false
    freeze
    ns
  end

  # @frozen
  #: (?untyped) -> String
  def _dump limit = -1
    sec = Primitive.rb_getiv(self, :__time_sec__)
    sub = subsec_exact
    f = Time.send(:fields_from_wall, sec, 0, 0, "UTC")

    year = f[0]
    max_year = 1900 + 0xffff
    year_extend = nil
    if year > max_year
      year_extend = year - max_year
      year = max_year
    elsif year < 1900
      year_extend = 1900 - year
      year = 1900
    end

    nano_total = sub * 1_000_000_000
    ns_int = nano_total.floor
    subnano = nano_total - ns_int
    u = ns_int / 1000
    n_rem = ns_int % 1000
    nano = n_rem + subnano

    p_word = (1 << 31) |
      (utc? ? 1 : 0) << 30 |
      (year - 1900) << 14 |
      (f[1] - 1) << 10 |
      f[2] << 5 |
      f[3]
    s_word = f[4] << 26 | f[5] << 20 | u

    str = [p_word, s_word].pack("VV")
    unless year_extend.nil?
      bytes = []
      v = year_extend
      while v > 0
        bytes << (v & 0xff)
        v >>= 8
      end
      ysize = bytes.size
      len_prefix = if ysize == 0
        "\x00".b
      elsif ysize < 123
        [ysize + 5].pack("C")
      else
        lbytes = []
        lv = ysize
        while lv > 0
          lbytes << (lv & 0xff)
          lv >>= 8
        end
        [lbytes.size].pack("C") + lbytes.pack("C*")
      end
      str << len_prefix << bytes.pack("C*")
    end

    # Copy user instance variables onto the dumped string.
    instance_variables.each do |iv|
      str.instance_variable_set(iv, instance_variable_get(iv))
    end

    if nano != 0
      if nano.is_a?(Rational) && nano.denominator != 1
        Primitive.rb_setiv(str, :nano_num, nano.numerator)
        Primitive.rb_setiv(str, :nano_den, nano.denominator)
      else
        Primitive.rb_setiv(str, :nano_num, nano.to_i)
        Primitive.rb_setiv(str, :nano_den, 1)
      end
    end

    if n_rem != 0
      d2 = n_rem / 100
      d1 = (n_rem / 10) % 10
      d0 = n_rem % 10
      b0 = (d2 << 4) | d1
      b1 = d0 << 4
      submicro = b1 == 0 ? [b0].pack("C") : [b0, b1].pack("CC")
      Primitive.rb_setiv(str, :submicro, submicro)
    end

    unless utc?
      off = utc_offset
      if off.is_a?(Rational) && off.denominator == 1
        off = off.numerator
      end
      Primitive.rb_setiv(str, :offset, off)
    end

    z = zone
    if Primitive.rb_getiv(self, :__time_mode__) == :zone
      z = z.name
    end
    Primitive.rb_setiv(str, :zone, z)
    str
  end

  # @frozen
  #: (untyped) -> void
  def marshal_load_into str
    str = Primitive.coerce_to(str, :str)
    nano_num = Primitive.rb_getiv(str, :nano_num)
    nano_den = Primitive.rb_getiv(str, :nano_den)
    submicro = Primitive.rb_getiv(str, :submicro)
    offset = Primitive.rb_getiv(str, :offset)
    z = Primitive.rb_getiv(str, :zone)
    year_iv = Primitive.rb_getiv(str, :year)

    str.instance_variables.each do |iv|
      instance_variable_set(iv, str.instance_variable_get(iv))
    end

    raise TypeError, "marshaled time format differ" if str.bytesize < 8

    p_word, s_word = str.byteslice(0, 8).unpack("VV")
    if (p_word & (1 << 31)) == 0
      gmt = false
      offset = nil
      sec = p_word
      u = s_word
      sub = u == 0 ? 0 : Rational(u, 1_000_000)
    else
      p_word &= ~(1 << 31)
      gmt = ((p_word >> 30) & 1) == 1
      y = year_iv.nil? ? (((p_word >> 14) & 0xffff) + 1900) : year_iv
      if str.bytesize > 8
        pos = 8
        c = str.getbyte(pos)
        pos += 1
        c = c - 256 if c >= 128
        if c == 0
          ysize = 0
        elsif c > 4
          ysize = c - 5
        elsif c > 0 && c <= 4
          raise TypeError, "marshaled time format differ" if pos + c > str.bytesize
          ysize = 0
          c.times { |i| ysize |= str.getbyte(pos + i) << (8 * i) }
          pos += c
        else
          raise TypeError, "marshaled time format differ"
        end
        raise TypeError, "marshaled time format differ" if ysize < 0 || pos + ysize > str.bytesize
        year_ext = 0
        ysize.times { |i| year_ext |= str.getbyte(pos + i) << (8 * i) }
        y = y == 1900 ? y - year_ext : y + year_ext
      end
      mon = (p_word >> 10) & 0xf
      if mon >= 12
        mon -= 12
        y += 1
      end
      mon += 1
      mday = (p_word >> 5) & 0x1f
      hr = p_word & 0x1f
      mn = (s_word >> 26) & 0x3f
      sc = (s_word >> 20) & 0x3f
      u = s_word & 0xfffff

      sub = u == 0 ? 0 : Rational(u, 1_000_000)
      if !nano_num.nil? && !nano_den.nil?
        nano = Rational(Time.send(:num_exact, nano_num), Time.send(:num_exact, nano_den))
        sub = sub + nano / 1_000_000_000
      elsif !submicro.nil?
        sm = Primitive.coerce_to(submicro, :str)
        ns = 0
        if sm.bytesize > 0
          b0 = sm.getbyte(0)
          d2 = b0 >> 4
          if d2 < 10
            ns += d2 * 100
            d1 = b0 & 0xf
            if d1 < 10
              ns += d1 * 10
              if sm.bytesize > 1
                d0 = sm.getbyte(1) >> 4
                ns += d0 if d0 < 10
              end
            end
          end
        end
        sub = sub + Rational(ns, 1_000_000_000) if ns != 0
      end
      sub = 0 if sub == 0
      sec = Time.send(:days_from_civil, y, mon, mday) * 86400 + hr * 3600 + mn * 60 + sc
    end

    if !offset.nil?
      begin
        off_num = Time.send(:num_exact, offset)
        Time.send(:validate_utc_offset, off_num)
        offset = off_num
      rescue StandardError
        offset = nil
      end
    end

    if gmt
      init_epoch sec, sub, :utc, 0, STR_UTC, false
    elsif !offset.nil?
      init_epoch sec, sub, :fixoff, offset, nil, false
    else
      init_epoch sec, sub, :local, nil, nil, false
    end

    unless z.nil?
      tz_obj = nil
      if self.class.respond_to?(:find_timezone)
        begin
          tz_obj = self.class.find_timezone(z)
        rescue StandardError
          tz_obj = nil
        end
      end
      if !tz_obj.nil? && !tz_obj.is_a?(String) && tz_obj.respond_to?(:utc_to_local)
        apply_tz_object_localtime tz_obj
      elsif z.is_a?(String)
        z_frozen = z.frozen? ? z : z.dup.freeze
        if Primitive.rb_getiv(self, :__time_mode__) == :fixoff
          Primitive.rb_setiv(self, :__time_zone__, z_frozen)
        elsif Primitive.rb_getiv(self, :__time_mode__) == :local
          f = Time.send(:local_fields_for, sec)
          Primitive.rb_setiv(self, :__time_offset__, f[6])
          Primitive.rb_setiv(self, :__time_zone__, f[10].nil? ? z_frozen : f[10])
          Primitive.rb_setiv(self, :__time_isdst__, f[9] == 1)
        end
      end
    end
  end

  # `__time_subsec__` holds whole nanoseconds as an Integer, and only a fraction that
  # isn't one as a Rational. A subsecond is below 1, so an Integer `subsec` here is
  # already nanoseconds.
  # @frozen
  #: (Integer, Integer | Rational, Symbol, untyped, untyped, bool) -> void
  def init_epoch sec, subsec, mode, offset, zone, isdst
    unless subsec.is_a?(Integer)
      ns = subsec * 1_000_000_000
      subsec = ns.numerator if ns.denominator == 1
    end
    Primitive.rb_setiv(self, :__time_sec__, sec)
    Primitive.rb_setiv(self, :__time_subsec__, subsec)
    Primitive.rb_setiv(self, :__time_mode__, mode)
    Primitive.rb_setiv(self, :__time_offset__, offset)
    Primitive.rb_setiv(self, :__time_zone__, zone)
    Primitive.rb_setiv(self, :__time_isdst__, isdst)
  end

  # @frozen
  #: () -> (Integer | Rational)
  def subsec_exact
    sub = Primitive.rb_getiv(self, :__time_subsec__)
    sub.is_a?(Integer) && sub != 0 ? Rational(sub, 1_000_000_000) : sub
  end

  # The subsecond scaled by 10**n, floored.
  # @frozen
  #: (Integer) -> Integer
  def subsec_digits n
    sub = Primitive.rb_getiv(self, :__time_subsec__)
    return (sub * 10**n).floor unless sub.is_a?(Integer)
    n <= 9 ? sub / 10**(9 - n) : sub * 10**(n - 9)
  end

  # @frozen
  #: (Time) -> void
  def copy_time_state orig
    Primitive.rb_setiv(self, :__time_sec__, Primitive.rb_getiv(orig, :__time_sec__))
    Primitive.rb_setiv(self, :__time_subsec__, Primitive.rb_getiv(orig, :__time_subsec__))
    Primitive.rb_setiv(self, :__time_mode__, Primitive.rb_getiv(orig, :__time_mode__))
    Primitive.rb_setiv(self, :__time_offset__, Primitive.rb_getiv(orig, :__time_offset__))
    Primitive.rb_setiv(self, :__time_zone__, Primitive.rb_getiv(orig, :__time_zone__))
    Primitive.rb_setiv(self, :__time_isdst__, Primitive.rb_getiv(orig, :__time_isdst__))
  end

  # @frozen
  #: (Time) -> void
  def initialize_copy orig
    copy_time_state orig
    freeze_unless_subclass
  end

  # A Time is always frozen. A subclass can have state of its own, so its instances
  # are left for it to freeze.
  # @frozen
  #: () -> self
  def freeze_unless_subclass
    freeze if Primitive.rb_obj_class(self).equal?(Time)
    self
  end

  # `getutc` and `getlocal` for `utc` and `localtime`, which a subclass's own versions
  # of those must not affect.
  # @frozen
  #: () -> Time
  def new_in_utc
    t = self.class.allocate
    Primitive.send(t, :init_epoch,
      Primitive.rb_getiv(self, :__time_sec__),
      Primitive.rb_getiv(self, :__time_subsec__),
      :utc, 0, STR_UTC, false)
    t.freeze if Primitive.rb_obj_class(t).equal?(Time)
    t
  end

  # @frozen
  #: (untyped) -> Time
  def new_in_zone utc_offset
    t = self.class.allocate
    sec = Primitive.rb_getiv(self, :__time_sec__)
    sub = Primitive.rb_getiv(self, :__time_subsec__)
    if utc_offset.nil?
      f = Time.send(:local_fields_for, sec)
      Primitive.send(t, :init_epoch, sec, sub, :local, f[6], f[10], f[9] == 1)
    else
      Primitive.send(t, :init_epoch, sec, sub, :local, nil, nil, false)
      Primitive.send(t, :apply_zone_to_instant, utc_offset)
    end
    t.freeze if Primitive.rb_obj_class(t).equal?(Time)
    t
  end

  # Builds a plain `Time` at `exact` keeping `self`'s timezone mode/offset/zone.
  # @frozen
  #: (Integer | Rational) -> Time
  def derived_time exact
    sec, subsec = Time.send(:split_exact, exact)
    mode = Primitive.rb_getiv(self, :__time_mode__)
    offset = Primitive.rb_getiv(self, :__time_offset__)
    zone = Primitive.rb_getiv(self, :__time_zone__)
    t = Time.allocate
    if mode == :zone
      Primitive.send(t, :init_epoch, sec, subsec, :zone, nil, zone, false)
      Primitive.send(t, :apply_tz_object_localtime, zone) if zone.respond_to?(:utc_to_local)
      if Primitive.rb_getiv(t, :__time_offset__).nil?
        Primitive.rb_setiv(t, :__time_offset__, offset)
      end
    elsif mode == :local
      Primitive.send(t, :init_epoch, sec, subsec, :local, nil, nil, false)
    else
      Primitive.send(t, :init_epoch, sec, subsec, mode, offset, zone, false)
    end
    t.freeze
  end

  # @frozen
  #: (Array[untyped], bool) -> void
  def init_from_calendar_legacy args, is_utc
    case args.size
    when 10
      sec, min, hour, mday, mon, year = args[0], args[1], args[2], args[3], args[4], args[5]
      isdst_arg = args[8]
      isdst_hint = isdst_arg.nil? ? nil : (isdst_arg ? true : false)
      cal_args = [year, mon, mday, hour, min, sec]
      usec_arg = nil
    when 1..7
      cal_args = args[0, 6]
      usec_arg = args.size == 7 ? args[6] : nil
      isdst_hint = nil
    else
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..7)"
    end
    init_from_calendar cal_args, nil, is_utc, isdst_hint, usec_arg
  end

  # @frozen
  #: (Array[untyped], untyped, bool, bool?, ?untyped) -> void
  def init_from_calendar cal_args, zone_arg, force_utc, isdst_hint, usec_arg = nil
    year_arg = cal_args[0]
    raise TypeError, "no implicit conversion of nil into Integer" if year_arg.nil?
    year = Time.send(:coerce_int_str, year_arg)

    # Read into 4 bits, as Ruby does: 13 to 15 are "mon out of range" below, and
    # anything wider "argument out of range".
    mon = Time.send(:to_bits, Time.send(:parse_month, cal_args[1]), 4)
    mday_arg = cal_args[2]
    mday = mday_arg.nil? ? 1 : Time.send(:to_bits, Time.send(:coerce_int_str, mday_arg), 5)

    raise ArgumentError, "mon out of range" if mon < 1 || mon > 12
    raise ArgumentError, "mday out of range" if mday < 1 || mday > 31

    case mon
    when 2
      leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
      mday2 = leap ? 29 : 28
      if mday > mday2
        mday -= mday2
        mon += 1
      end
    when 4, 6, 9, 11
      if mday == 31
        mon += 1
        mday = 1
      end
    end

    hour_arg = cal_args[3]
    hour = hour_arg.nil? ? 0 : Time.send(:to_bits, Time.send(:coerce_int_str, hour_arg), 5)
    raise ArgumentError, "hour out of range" if hour > 24

    min_arg = cal_args[4]
    min = min_arg.nil? ? 0 : Time.send(:to_bits, Time.send(:coerce_int_str, min_arg), 6)
    raise ArgumentError, "min out of range" if min > (hour == 24 ? 0 : 59)

    sec_arg = cal_args[5]
    subsec = 0
    if sec_arg.nil?
      sec_int = 0
    elsif sec_arg.is_a?(Integer)
      sec_int = Time.send(:to_bits, sec_arg, 6)
    elsif sec_arg.is_a?(String)
      sec_int = Time.send(:to_bits, Time.send(:parse_base10_int, sec_arg), 6)
    elsif sec_arg.is_a?(Float) || sec_arg.is_a?(Rational)
      exact = Time.send(:num_exact, sec_arg)
      s_int, s_rem = Time.send(:split_exact, exact)
      sec_int = Time.send(:to_bits, s_int, 6)
      subsec = s_rem
    elsif sec_arg.respond_to?(:to_str)
      s = sec_arg.to_str
      raise TypeError, "can't convert #{sec_arg.class} to String" unless s.is_a?(String)
      sec_int = Time.send(:to_bits, Time.send(:parse_base10_int, s), 6)
    else
      exact = Time.send(:num_exact, sec_arg)
      s_int, s_rem = Time.send(:split_exact, exact)
      sec_int = Time.send(:to_bits, s_int, 6)
      subsec = s_rem
    end
    raise ArgumentError, "sec out of range" if sec_int > (hour == 24 ? 0 : 60)

    unless usec_arg.nil?
      u_exact = Time.send(:num_exact, usec_arg)
      raise ArgumentError, "usec out of range" if u_exact < 0 || u_exact >= 1_000_000
      subsec = u_exact == 0 ? 0 : Rational(u_exact, 1_000_000)
    end

    if hour == 24
      hour = 0
      # Add 1 day to civil date
      days = Time.send(:days_from_civil, year, mon, mday) + 1
      year, mon, mday, = Time.send(:civil_from_days, days)
    end

    if sec_int == 60
      wall = Time.send(:days_from_civil, year, mon, mday) * 86400 + hour * 3600 + min * 60 + 60
      days, rem = wall.divmod(86400)
      hour, rem = rem.divmod(3600)
      min, sec_int = rem.divmod(60)
      year, mon, mday, = Time.send(:civil_from_days, days)
    end

    init_from_validated_vtm year, mon, mday, hour, min, sec_int, subsec, zone_arg, force_utc, isdst_hint
  end

  # @frozen
  #: (Integer, Integer, Integer, Integer, Integer, Integer, Integer | Rational, untyped, bool, bool?) -> void
  def init_from_validated_vtm year, mon, mday, hour, min, sec_int, subsec, zone_arg, force_utc, isdst_hint
    wall_sec = Time.send(:days_from_civil, year, mon, mday) * 86400 + hour * 3600 + min * 60 + sec_int

    if force_utc
      init_epoch wall_sec, subsec, :utc, 0, STR_UTC, false
      return
    end

    if zone_arg.nil?
      epoch_sec, f = Time.send(:find_local_epoch, year, mon, mday, hour, min, sec_int, isdst_hint)
      init_epoch epoch_sec, subsec, :local, f[6], f[10], f[9] == 1
      return
    end

    if maybe_tzobj?(zone_arg) && zone_arg.respond_to?(:local_to_utc)
      init_with_tz_object_timelocal zone_arg, wall_sec, subsec
      return
    end

    parsed = Time.send(:parse_utc_offset_arg, zone_arg)
    if parsed == :utc
      init_epoch wall_sec, subsec, :utc, 0, STR_UTC, false
    elsif !parsed.nil?
      Time.send(:validate_utc_offset, parsed)
      epoch_sec, epoch_sub = Time.send(:split_exact, (wall_sec + subsec) - parsed)
      init_epoch epoch_sec, epoch_sub, :fixoff, parsed, nil, false
    else
      # String that did not match offset format: try find_timezone on receiver's class.
      if self.class.respond_to?(:find_timezone)
        tz = self.class.find_timezone(zone_arg)
        if !tz.nil? && tz.respond_to?(:local_to_utc)
          init_with_tz_object_timelocal tz, wall_sec, subsec
          return
        end
      end
      Time.send(:raise_invalid_utc_offset, zone_arg)
    end
  end

  # Parses ISO-8601-like string for `Time.new(str, in: ..., precision: ...)`.
  # @frozen
  #: (String, untyped, untyped) -> void
  def init_from_string str, in_zone, precision
    unless str.encoding.ascii_compatible?
      raise ArgumentError, "time string should have ASCII compatible encoding"
    end

    prec = if precision.nil?
      nil
    elsif precision.is_a?(Integer)
      precision < 0 ? nil : precision
    elsif precision.respond_to?(:to_int)
      i = precision.to_int
      raise TypeError, "no implicit conversion of #{precision.class} into Integer" unless i.is_a?(Integer)
      i < 0 ? nil : i
    else
      raise TypeError, "no implicit conversion of #{precision.class} into Integer"
    end

    len = str.bytesize
    if len == 0 || ascii_space?(str.getbyte(0)) || ascii_space?(str.getbyte(len - 1))
      raise ArgumentError, "can't parse: #{str.inspect}"
    end

    pos = 0
    neg = false
    b0 = str.getbyte(0)
    if b0 == 43 || b0 == 45 # + or -
      neg = (b0 == 45)
      pos = 1
    end

    y_start = pos
    pos += 1 while pos < len && ascii_digit?(str.getbyte(pos))
    ndigits = pos - y_start
    raise ArgumentError, "can't parse: #{str.inspect}" if ndigits == 0
    if ndigits < 4
      raise ArgumentError, "year must be 4 or more digits: #{str.byteslice(y_start, ndigits)}"
    end
    year = str.byteslice(y_start, ndigits).to_i
    year = -year if neg

    if pos == len
      init_from_validated_vtm year, 1, 1, 0, 0, 0, 0, in_zone, false, nil
      return
    end

    mon = -1
    mday = -1
    hour = -1
    min = -1
    sec = -1
    subsec = 0

    if pos < len && str.getbyte(pos) == 45 # -
      mon, pos = parse_two_digits_field(str, pos + 1, "mon", 4, "-")
      if pos < len && str.getbyte(pos) == 45 # -
        mday, pos = parse_two_digits_field(str, pos + 1, "mday", 5, "-")
        if pos < len && (str.getbyte(pos) == 32 || str.getbyte(pos) == 84) # ' ' or 'T'
          time_part = pos + 1
          if time_part < len && ascii_digit?(str.getbyte(time_part))
            hour, pos = parse_two_digits_field(str, time_part, "hour", 5, nil)
            if pos < len && str.getbyte(pos) == 46 # .
              raise ArgumentError, "fraction hour is not supported: #{str.byteslice(time_part, pos + 1 - time_part)}"
            end
            unless pos < len && str.getbyte(pos) == 58 # :
              raise ArgumentError, "missing min part: #{str.byteslice(time_part, [pos + 1, len].min - time_part)}"
            end
            min, pos = parse_two_digits_field(str, pos + 1, "min", 6, ":")
            if pos < len && str.getbyte(pos) == 46 # .
              raise ArgumentError, "fraction min is not supported: #{str.byteslice(time_part, pos + 1 - time_part)}"
            end
            unless pos < len && str.getbyte(pos) == 58 # :
              raise ArgumentError, "missing sec part: #{str.byteslice(time_part, [pos + 1, len].min - time_part)}"
            end
            sec, pos = parse_two_digits_field(str, pos + 1, "sec", 6, ":")
            if pos < len && str.getbyte(pos) == 46 # .
              pos += 1
              f_start = pos
              pos += 1 while pos < len && ascii_digit?(str.getbyte(pos))
              f_len = pos - f_start
              if f_len == 0
                extra = pos < len ? 1 : 0
                raise ArgumentError, "subsecond expected after dot: #{str.byteslice(time_part, pos - time_part + extra)}"
              end
              keep = prec.nil? ? f_len : (prec < f_len ? prec : f_len)
              if keep > 0
                num = str.byteslice(f_start, keep).to_i
                subsec = num == 0 ? 0 : Rational(num, 10**keep)
              end
            end
          end
        end
      end
    end

    pos += 1 while pos < len && ascii_space?(str.getbyte(pos))
    z_start = pos
    pos += 1 while pos < len && !ascii_space?(str.getbyte(pos))
    z_end = pos
    pos += 1 while pos < len && ascii_space?(str.getbyte(pos))

    if pos < len
      raise ArgumentError, "can't parse at: #{str.byteslice(pos, len - pos)}"
    end

    zone_arg = if z_end > z_start
      str.byteslice(z_start, z_end - z_start)
    else
      raise ArgumentError, "no time information" if hour == -1
      in_zone
    end

    raise ArgumentError, "no time information" if hour == -1

    mon = 1 if mon < 0
    mday = 1 if mday < 0
    raise ArgumentError, "mon out of range" if mon < 1 || mon > 12
    raise ArgumentError, "mday out of range" if mday < 1 || mday > 31
    case mon
    when 2
      leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
      mday2 = leap ? 29 : 28
      if mday > mday2
        mday -= mday2
        mon += 1
      end
    when 4, 6, 9, 11
      if mday == 31
        mon += 1
        mday = 1
      end
    end
    raise ArgumentError, "hour out of range" if hour > 24
    raise ArgumentError, "min out of range" if min > (hour == 24 ? 0 : 59)
    raise ArgumentError, "sec out of range" if sec > (hour == 24 ? 0 : 60)

    if hour == 24
      hour = 0
      days = Time.send(:days_from_civil, year, mon, mday) + 1
      year, mon, mday, = Time.send(:civil_from_days, days)
    end
    if sec == 60
      wall = Time.send(:days_from_civil, year, mon, mday) * 86400 + hour * 3600 + min * 60 + 60
      days, rem = wall.divmod(86400)
      hour, rem = rem.divmod(3600)
      min, sec = rem.divmod(60)
      year, mon, mday, = Time.send(:civil_from_days, days)
    end

    init_from_validated_vtm year, mon, mday, hour, min, sec, subsec, zone_arg, false, nil
  end

  # @frozen
  #: (String, Integer, String, Integer, String?) -> [Integer, Integer]
  def parse_two_digits_field str, start, name, bits, prefix
    len = str.bytesize
    i = start
    i += 1 while i < len && ascii_digit?(str.getbyte(i))
    nd = i - start
    if nd != 2
      ctx_start = prefix ? start - 1 : [start - 1, 0].max
      ctx = str.byteslice(ctx_start, [len - ctx_start, 11].min)
      if prefix
        raise ArgumentError, "two digits #{name} is expected after '#{prefix}': #{ctx}"
      else
        raise ArgumentError, "two digits #{name} is expected: #{ctx}"
      end
    end
    val = (str.getbyte(start) - 48) * 10 + (str.getbyte(start + 1) - 48)
    raise ArgumentError, "#{name} out of range" if val >= (1 << bits)
    [val, start + 2]
  end

  # @frozen
  #: (Integer?) -> bool
  def ascii_digit? b
    !b.nil? && b >= 48 && b <= 57
  end

  # @frozen
  #: (Integer?) -> bool
  def ascii_space? b
    b == 32 || b == 9 || b == 10 || b == 11 || b == 12 || b == 13
  end

  # @frozen
  #: (untyped) -> bool
  def maybe_tzobj? obj
    !obj.nil? && !obj.is_a?(Integer) && !obj.is_a?(Float) && !obj.is_a?(Rational) && !obj.is_a?(String)
  end

  # Builds a UTC Time-like object with subsec=0 for timezone object callbacks.
  # @frozen
  #: (Integer) -> Time
  def utc_tm_for sec
    t = Time.allocate
    Primitive.send(t, :init_epoch, sec, 0, :utc, 0, STR_UTC, false)
    t.freeze
  end

  # @frozen
  #: (untyped, Integer, Integer | Rational) -> void
  def init_with_tz_object_timelocal zone_obj, wall_sec, subsec
    tm = utc_tm_for(wall_sec)
    utc = zone_obj.local_to_utc(tm)
    utc_sec = if utc.is_a?(Time)
      Primitive.rb_getiv(utc, :__time_sec__) + Primitive.send(utc, :subsec_exact)
    else
      utc.to_i
    end
    off = wall_sec - utc_sec
    Time.send(:validate_utc_offset, off)
    isdst = (zone_obj.respond_to?(:dst?) && zone_obj.dst?(tm)) ? true : false
    epoch_sec, epoch_sub = Time.send(:split_exact, utc_sec + subsec)
    init_epoch epoch_sec, epoch_sub, :zone, off, zone_obj, isdst
  end

  # @frozen
  #: (untyped) -> void
  def apply_tz_object_localtime zone_obj
    utc_sec = Primitive.rb_getiv(self, :__time_sec__)
    tm = utc_tm_for(utc_sec)
    local = zone_obj.utc_to_local(tm)
    if local.is_a?(Time)
      local_sec = Primitive.rb_getiv(local, :__time_sec__) + Primitive.send(local, :subsec_exact)
      if Primitive.rb_getiv(local, :__time_mode__) == :fixoff
        off_l = Primitive.rb_getiv(local, :__time_offset__)
        local_sec += off_l if off_l && off_l != 0
      end
      isdst_local = local.dst?
    elsif local.is_a?(Integer)
      local_sec = local
      isdst_local = false
    else
      # Validate required calendar accessors on custom Time-like objects.
      Time.send(:coerce_int_str, local.year)
      Time.send(:parse_month, local.mon)
      Time.send(:to_bits, Time.send(:coerce_int_str, local.mday), 5)
      Time.send(:to_bits, Time.send(:coerce_int_str, local.hour), 5)
      Time.send(:to_bits, Time.send(:coerce_int_str, local.min), 6)
      Time.send(:to_bits, Time.send(:coerce_int_str, local.sec), 6)
      isdst_local = local.isdst ? true : false
      local_sec = local.to_i
    end

    off = local_sec - utc_sec
    Time.send(:validate_utc_offset, off)
    isdst = zone_obj.respond_to?(:dst?) ? (zone_obj.dst?(tm) ? true : false) : isdst_local

    Primitive.rb_setiv(self, :__time_mode__, :zone)
    Primitive.rb_setiv(self, :__time_offset__, off)
    Primitive.rb_setiv(self, :__time_zone__, zone_obj)
    Primitive.rb_setiv(self, :__time_isdst__, isdst)
  end

  # Applies a timezone/offset argument to an existing instant (used by `localtime`, `getlocal`, `Time.now(in:)`, `Time.at(..., in:)`).
  # @frozen
  #: (untyped) -> void
  def apply_zone_to_instant arg
    if maybe_tzobj?(arg) && arg.respond_to?(:utc_to_local)
      apply_tz_object_localtime arg
      return
    end

    parsed = Time.send(:parse_utc_offset_arg, arg)
    if parsed == :utc
      Primitive.rb_setiv(self, :__time_mode__, :utc)
      Primitive.rb_setiv(self, :__time_offset__, 0)
      Primitive.rb_setiv(self, :__time_zone__, STR_UTC)
      Primitive.rb_setiv(self, :__time_isdst__, false)
    elsif !parsed.nil?
      Time.send(:validate_utc_offset, parsed)
      Primitive.rb_setiv(self, :__time_mode__, :fixoff)
      Primitive.rb_setiv(self, :__time_offset__, parsed)
      Primitive.rb_setiv(self, :__time_zone__, nil)
      Primitive.rb_setiv(self, :__time_isdst__, false)
    else
      if self.class.respond_to?(:find_timezone)
        tz = self.class.find_timezone(arg)
        if !tz.nil? && tz.respond_to?(:utc_to_local)
          apply_tz_object_localtime tz
          return
        end
      end
      Time.send(:raise_invalid_utc_offset, arg)
    end
  end

  # Calendar fields `[year, mon, mday, hour, min, sec, utc_offset, wday, yday0, isdst, zone]`.
  # @frozen
  #: () -> Array[untyped]
  def fields
    sec = Primitive.rb_getiv(self, :__time_sec__)
    sub = Primitive.rb_getiv(self, :__time_subsec__)
    off = Primitive.rb_getiv(self, :__time_offset__)
    return Time.send(:local_fields_for, sec) if off.nil?

    zone = Primitive.rb_getiv(self, :__time_zone__)
    isdst = Primitive.rb_getiv(self, :__time_isdst__) ? 1 : 0
    # The subsecond is below 1, so it never carries into the wall second.
    wall = off.is_a?(Integer) ? sec + off : (sec + sub + off).floor
    Time.send(:fields_from_wall, wall, off, isdst, zone)
  end

  # " UTC", or the offset as " +HHMM" (with seconds appended in `inspect` when nonzero).
  # @frozen
  #: (Integer | Rational, bool) -> String
  def zone_suffix off, with_seconds
    return " UTC" if utc?
    off = off.round
    sign = off < 0 ? "-" : "+"
    off = off.abs
    s = format(" %s%02d%02d", sign, off / 3600, off % 3600 / 60)
    s << format("%02d", off % 60) if with_seconds && off % 60 != 0
    s
  end

  # Appends `fmt` expanded against the calendar `f` to `out`; false when `fmt` ends
  # inside a directive. Directives it does not know are copied as written.
  # @frozen
  #: (String, String, Array[untyped], String) -> bool
  def strftime_into out, fmt, f, top
    len = fmt.bytesize
    i = 0
    while i < len
      start = i
      i += 1 while i < len && fmt.getbyte(i) != 37 # %
      Primitive.rb_str_append_raw(out, fmt.byteslice(start, i - start)) if i > start
      break if i == len

      sp = i
      precision = -1
      left = chcase = upper = lower = false
      padding = nil
      colons = 0
      text = nil
      while true
        i += 1
        return false if i >= len
        case c = fmt.getbyte(i)
        when 37 # %
          text = "%"
        when 110 # n
          text = "\n"
        when 116 # t
          text = "\t"
        when 97, 65, 98, 66, 104 # a A b B h
          if chcase
            chcase = lower = false
            upper = true
          end
          text = case c
          when 97 then STRFTIME_DAYS[f[7]][0, 3] # a
          when 65 then STRFTIME_DAYS[f[7]] # A
          when 66 then STRFTIME_MONTHS[f[1] - 1] # B
          else STRFTIME_MONTHS[f[1] - 1][0, 3]
          end
        when 112, 80 # p P
          if (c == 112 && chcase) || (c == 80 && !chcase && !upper) # p, P
            upper = chcase = false
            lower = true
          end
          text = f[3] < 12 ? "AM" : "PM"
        when 90 # Z
          if chcase
            upper = chcase = false
            lower = true
          end
          text = strftime_zone_text(out, strftime_zone_name(f))
        when 99 # c
          text = strftime_sub("%a %b %e %H:%M:%S %Y", f, top, upper, lower, precision, padding, out)
        when 120, 68 # x D
          text = strftime_sub("%m/%d/%y", f, top, upper, lower, precision, padding, out)
        when 88, 84 # X T
          text = strftime_sub("%H:%M:%S", f, top, upper, lower, precision, padding, out)
        when 114 # r
          text = strftime_sub("%I:%M:%S %p", f, top, upper, lower, precision, padding, out)
        when 82 # R
          text = strftime_sub("%H:%M", f, top, upper, lower, precision, padding, out)
        when 118 # v
          text = strftime_sub("%e-%^b-%4Y", f, top, upper, lower, precision, padding, out)
        when 70 # F
          text = strftime_sub("%Y-%m-%d", f, top, upper, lower, precision, padding, out)
        when 100 # d
          strftime_num out, f[2], "0", 2, precision, padding, left, top
        when 101 # e
          strftime_num out, f[2], " ", 2, precision, padding, left, top
        when 72 # H
          strftime_num out, f[3], "0", 2, precision, padding, left, top
        when 107 # k
          strftime_num out, f[3], " ", 2, precision, padding, left, top
        when 73 # I
          strftime_num out, (f[3] + 11) % 12 + 1, "0", 2, precision, padding, left, top
        when 108 # l
          strftime_num out, (f[3] + 11) % 12 + 1, " ", 2, precision, padding, left, top
        when 106 # j
          strftime_num out, f[8] + 1, "0", 3, precision, padding, left, top
        when 109 # m
          strftime_num out, f[1], "0", 2, precision, padding, left, top
        when 77 # M
          strftime_num out, f[4], "0", 2, precision, padding, left, top
        when 83 # S
          strftime_num out, f[5], "0", 2, precision, padding, left, top
        when 115 # s
          strftime_num out, to_i, "0", 1, precision, padding, left, top
        when 85 # U
          strftime_num out, strftime_week(f[8], f[7], 0), "0", 2, precision, padding, left, top
        when 87 # W
          strftime_num out, strftime_week(f[8], f[7], 1), "0", 2, precision, padding, left, top
        when 119 # w
          strftime_num out, f[7], "0", 1, precision, padding, left, top
        when 117 # u
          strftime_num out, f[7] == 0 ? 7 : f[7], "0", 1, precision, padding, left, top
        when 121 # y
          strftime_num out, f[0] % 100, "0", 2, precision, padding, left, top
        when 89 # Y
          strftime_num out, f[0], "0", f[0] < 0 ? 5 : 4, precision, padding, left, top
        when 67 # C
          strftime_num out, f[0].div(100), "0", 2, precision, padding, left, top
        when 86 # V
          strftime_num out, strftime_iso_week(f[0], f[1], f[2], f[7], f[8]), "0", 2, precision, padding, left, top
        when 71, 103 # G g
          w = strftime_iso_week(f[0], f[1], f[2], f[7], f[8])
          y = f[0]
          if f[1] == 12 && w == 1
            y += 1
          elsif f[1] == 1 && w >= 52
            y -= 1
          end
          if c == 71 # G
            strftime_num out, y, "0", y < 0 ? 5 : 4, precision, padding, left, top
          else
            strftime_num out, y % 100, "0", 2, precision, padding, left, top
          end
        when 76, 78 # L N
          precision = c == 76 ? 3 : 9 if precision <= 0 # L
          strftime_need out, precision, top
          digits = subsec_digits(precision).to_s
          out << "0" * (precision - digits.bytesize) << digits
        when 122 # z
          if colons > 3
            i -= 1
            text = fmt.byteslice(sp, i - sp + 1)
            precision = -1
            upper = lower = false
          else
            strftime_zone out, colons, precision, padding, left, f, top
          end
        when 69, 79 # E O
          allowed = c == 69 ? "cCxXyY" : "deHkIlmMSuUVwWy" # E
          nxt = i + 1 < len ? fmt.getbyte(i + 1) : nil
          next if nxt && allowed.bytes.include?(nxt)
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 45 # -
          if precision <= 0
            left = true
            padding = nil
            precision = 0
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 94 # ^
          if precision <= 0
            upper = true
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 35 # #
          if precision <= 0
            chcase = true
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 95 # _
          if precision <= 0
            padding = " "
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 58 # :
          colons = 1
          ok = false
          while colons <= 3
            break if i + colons >= len
            nxt = fmt.getbyte(i + colons)
            if nxt == 122 # z
              ok = true
              break
            end
            break unless nxt == 58 # :
            colons += 1
          end
          if ok || colons > 3
            i += colons - 1
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 48..57 # 0-9
          padding = "0" if c == 48 # 0
          n = 0
          while i < len && (b = fmt.getbyte(i)) >= 48 && b <= 57 # 0-9
            n = n * 10 + (b - 48)
            i += 1
          end
          i -= 1
          if n <= 2147483647
            precision = n
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        else
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        end
        break
      end
      i += 1

      next if text.nil? || text.empty?
      if !left && precision > text.bytesize
        strftime_need out, precision, top
        out << (padding || " ") * (precision - text.bytesize)
      end
      if upper && !lower
        text = text.tr("a-z", "A-Z")
      elsif lower && !upper
        text = text.tr("A-Z", "a-z")
      end
      # ASCII, a copy of `fmt`, or a zone `strftime_zone_text` reconciled with `out`.
      Primitive.rb_str_append_raw(out, text)
    end
    true
  end

  # `%Z`: `out` takes an encoding compatible with the zone's, or the zone is converted
  # to `out`'s with replacement, so a zone name never raises.
  # @frozen
  #: (String, String) -> String
  def strftime_zone_text out, zone
    enc = Encoding.compatible?(out, zone)
    if enc&.ascii_compatible?
      out.force_encoding(enc)
      zone
    else
      zone.encode(out.encoding, invalid: :replace, undef: :replace)
    end
  end

  # @frozen
  #: (Array[untyped]) -> String
  def strftime_zone_name f
    return "UTC" if utc?
    z = zone
    return "" if z.nil?
    return z if z.is_a?(String)
    if z.respond_to?(:abbr)
      ab = z.abbr(utc_tm_for(to_i))
      return ab.nil? ? "" : ab.to_s
    end
    ""
  end

  # A composite directive like `%c`, expanded and padded into `out` here, so the
  # caller gets nothing back to append.
  # @frozen
  #: (String, Array[untyped], String, bool, bool, Integer, String?, String) -> nil
  def strftime_sub fmt, f, top, upper, lower, precision, padding, out
    sub = +""
    strftime_into sub, fmt, f, top
    if upper && !lower
      sub = sub.tr("a-z", "A-Z")
    elsif lower && !upper
      sub = sub.tr("A-Z", "a-z")
    end
    if precision > sub.bytesize
      strftime_need out, precision, top
      out << (padding || " ") * (precision - sub.bytesize)
    end
    out << sub
    nil
  end

  # The C `%0*d` / `%*d` a numeric directive formats with.
  # @frozen
  #: (String, Integer, String, Integer, Integer, String?, bool, String) -> void
  def strftime_num out, val, def_pad, def_prec, precision, padding, left, top
    width = left ? 1 : (precision <= 0 ? def_prec : precision)
    strftime_need out, width, top
    digits = val.abs.to_s
    sign = val < 0 ? "-" : ""
    fill = width - sign.bytesize - digits.bytesize
    if padding == "0" || (padding.nil? && def_pad == "0")
      out << sign
      out << "0" * fill if fill > 0
    else
      out << " " * fill if fill > 0
      out << sign
    end
    out << digits
  end

  # `%z` with 0 to 3 colons.
  # @frozen
  #: (String, Integer, Integer, String?, bool, Array[untyped], String) -> bool
  def strftime_zone out, colons, precision, padding, left, f, top
    off = utc? ? 0 : f[6].round
    negative = off < 0 || (utc? && left)
    off = off.abs
    size = case colons
    when 0 then 5
    when 1 then 6
    when 2 then 9
    else off % 3600 == 0 ? 3 : (off % 60 == 0 ? 6 : 9)
    end
    precision = size if precision < size
    strftime_need out, precision, top
    precision -= size - 2
    hours = (off / 3600).to_s
    sign = negative ? "-" : "+"
    if padding == " "
      fill = precision - hours.bytesize
      out << " " * fill if fill > 0
      out << sign << hours
    else
      out << sign
      out << "0" * (precision - hours.bytesize) if precision > hours.bytesize
      out << hours
    end
    off %= 3600
    return true if colons == 3 && off == 0
    out << ":" if colons >= 1
    out << format("%02d", off / 60)
    off %= 60
    return true if colons == 3 && off == 0
    out << ":" << format("%02d", off) if colons >= 2
    true
  end

  # Room for `n` more bytes, within a megabyte of output per format byte.
  # @frozen
  #: (String, Integer, String) -> void
  def strftime_need out, n, top
    limit = top.bytesize * 1048576
    limit = 1024 if limit < 1024
    raise Errno::ERANGE, top if out.bytesize + n * 2 > limit
  end

  # Week of the year, the first starting on `first` (0 Sunday, 1 Monday).
  # @frozen
  #: (Integer, Integer, Integer) -> Integer
  def strftime_week yday, wday, first
    wday = wday == 0 ? 6 : wday - 1 if first == 1
    w = (yday + 7 - wday) / 7
    w < 0 ? 0 : w
  end

  # The ISO 8601 week number.
  # @frozen
  #: (Integer, Integer, Integer, Integer, Integer) -> Integer
  def strftime_iso_week year, mon, mday, wday, yday
    week = strftime_week(yday, wday, 1)
    jan1 = wday - yday % 7
    jan1 += 7 if jan1 < 0
    case jan1
    when 1
    when 2, 3, 4
      week += 1
    else
      if week == 0
        last = year - 1
        leap = (last % 4 == 0 && last % 100 != 0) || last % 400 == 0
        week = strftime_iso_week(last, 12, 31, jan1 == 0 ? 6 : jan1 - 1, leap ? 365 : 364)
      end
    end
    if mon == 12 && ((wday == 1 && mday >= 29) || (wday == 2 && mday >= 30) || (wday == 3 && mday == 31))
      week = 1
    end
    week
  end
end
