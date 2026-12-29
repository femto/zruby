class Complex
  I = Primitive.rb_complex_raw(0, 1)

  class << self
    # @frozen
    #: (?Numeric, ?Numeric) -> (Complex | [Numeric, Numeric])
    def rectangular real, imag = 0
      Primitive.rb_complex_raw(real_check(real), real_check(imag))
    end
    alias rect rectangular

    # @frozen
    #: (Numeric, ?Numeric) -> Complex
    def polar abs, arg = 0
      polar_real real_check(abs), real_check(arg)
    end

    # CRuby's `nucomp_real_check`: a Complex on the real line stands for its
    # real part.
    # @frozen
    #: (untyped) -> Numeric
    def real_check x
      return x if x.is_a?(Integer) || x.is_a?(Float) || x.is_a?(Rational)
      return x.real if x.is_a?(Complex) && x.imaginary == 0
      raise TypeError, "not a real" unless x.is_a?(Numeric) && x.real?
      x
    end

    # CRuby's `f_complex_polar_real`.
    # @frozen
    #: (Numeric, Numeric) -> Complex
    def polar_real abs, arg
      if abs == 0 || arg == 0
        return Primitive.rb_complex_raw(abs, 0.0)
      end
      if arg.is_a?(Float)
        if arg == Math::PI
          return Primitive.rb_complex_raw(-abs, 0.0)
        elsif arg == Math::PI / 2.0
          return Primitive.rb_complex_raw(0.0, abs)
        elsif arg == Math::PI / 2.0 + Math::PI
          return Primitive.rb_complex_raw(0.0, -abs)
        end
      end
      Primitive.rb_complex_raw(abs * Math.cos(arg), abs * Math.sin(arg))
    end
    private :real_check, :polar_real

    # @frozen
    #: (String) -> Complex
    def parse str
      raise ArgumentError, "string contains null byte" if str.include?("\0")
      v = scan str.sub(/\A\s*/, "")
      raise ArgumentError, "invalid value for convert(): #{str.inspect}" if v.nil? || !v[1].match?(/\A\s*\z/)
      v[0]
    end

    # Reads the complex at the front of str, returning it with the rest of str.
    # @frozen
    #: (String) -> [Complex, String]?
    def scan str
      a = scan_number str, true
      if a.nil?
        m = /\A([-+])?[iIjJ]/.match(str)
        return nil if m.nil?
        return [Primitive.rb_complex_raw(0, m[1] == "-" ? -1 : 1), m.post_match]
      end
      real, rest = a
      if (m = /\A[iIjJ]/.match(rest))
        return [Primitive.rb_complex_raw(0, real), m.post_match]
      end
      if rest.start_with?("@") && (b = scan_number(rest[1..], true))
        return [polar(real, b[0]), b[1]]
      end
      if (m = /\A[-+]/.match(rest))
        b = scan_number(m.post_match, false) || [1, m.post_match]
        if (unit = /\A[iIjJ]/.match(b[1]))
          imag = m[0] == "-" ? -b[0] : b[0]
          return [Primitive.rb_complex_raw(real, imag), unit.post_match]
        end
      end
      [Primitive.rb_complex_raw(real, 0), rest]
    end

    # An Integer, a Float when there is a point or an exponent, or a Rational
    # when there is a slash.
    # @frozen
    #: (String, bool) -> [Numeric, String]?
    def scan_number str, signed
      m = /\A([-+])?(?:\d+(?:_\d+)*(?:\.\d+(?:_\d+)*)?|\.\d+(?:_\d+)*)([eE][-+]?\d+(?:_\d+)*)?(\/\d+(?:_\d+)*)?/.match(str)
      return nil if m.nil? || (!signed && !m[1].nil?)

      t = m[0]
      n = if !m[3].nil?
        Primitive.send(Rational, :parse, t)
      elsif !m[2].nil? || t.include?(".")
        Float(t)
      else
        t.to_i
      end
      [n, m.post_match]
    end
    private :parse, :scan, :scan_number
  end

  # @frozen
  #: () -> Numeric
  def real
    @real
  end

  # @frozen
  #: () -> Numeric
  def imaginary
    @imaginary
  end

  alias imag imaginary

  # @frozen
  #: () -> [Numeric, Numeric]
  def rectangular
    [@real, @imaginary]
  end
  alias rect rectangular

  # @frozen
  #: () -> Float
  def arg
    Math.atan2(@imaginary, @real)
  end
  alias angle arg
  alias phase arg

  # @frozen
  #: () -> [Numeric, Float]
  def polar
    [abs, arg]
  end

  #: (Numeric) -> Complex
  def + other
    if other.is_a?(Complex)
      Primitive.rb_complex_raw(@real + other.real, @imaginary + other.imaginary)
    elsif other.is_a?(Numeric) && other.real?
      Primitive.rb_complex_raw(@real + other, @imaginary)
    else
      coerce_bin other, :+
    end
  end

  #: (Numeric) -> Complex
  def - other
    if other.is_a?(Complex)
      Primitive.rb_complex_raw(@real - other.real, @imaginary - other.imaginary)
    elsif other.is_a?(Numeric) && other.real?
      Primitive.rb_complex_raw(@real - other, @imaginary)
    else
      coerce_bin other, :-
    end
  end

  #: (Numeric) -> Complex
  def * other
    if other.is_a?(Complex)
      comp_mul @real, @imaginary, other.real, other.imaginary
    elsif other.is_a?(Numeric) && other.real?
      Primitive.rb_complex_raw(@real * other, @imaginary * other)
    else
      coerce_bin other, :*
    end
  end

  #: (Numeric) -> Complex
  def / other
    if other.is_a?(Complex)
      a = @real
      b = @imaginary
      c = other.real
      d = other.imaginary
      flo = a.is_a?(Float) || b.is_a?(Float) || c.is_a?(Float) || d.is_a?(Float)
      if c.abs > d.abs
        r = d.quo(c)
        n = c * (1 + r * r)
        x = (a + b * r).quo(n)
        y = (b - a * r).quo(n)
      else
        r = c.quo(d)
        n = d * (1 + r * r)
        x = (a * r + b).quo(n)
        y = (b * r - a).quo(n)
      end
      x, y = canonical(x), canonical(y) unless flo
      Primitive.rb_complex_raw(x, y)
    elsif other.is_a?(Numeric) && other.real?
      Primitive.rb_complex_raw(canonical(@real.quo(other)), canonical(@imaginary.quo(other)))
    else
      coerce_bin other, :quo
    end
  end

  # @frozen
  alias quo /

  # @frozen
  #: (Numeric) -> Complex
  def fdiv other
    raise NotImplementedError, "Complex#fdiv with a Complex" if other.is_a?(Complex)
    Primitive.rb_complex_raw(@real.fdiv(other), @imaginary.fdiv(other))
  end

  # CRuby's `rb_complex_pow`.
  #: (Numeric) -> Complex
  def ** other
    if other.is_a?(Numeric) && !other.is_a?(Float) && other == 0
      return Primitive.rb_complex_raw(1, 0)
    end
    if other.is_a?(Rational) && other.denominator == 1
      other = other.numerator
    end
    if other.is_a?(Complex) && !other.imaginary.is_a?(Float) && other.imaginary == 0
      other = other.real
    end
    return Primitive.rb_complex_raw(@real, @imaginary) if other.equal?(1)

    if other.is_a?(Integer)
      result = pow_for_special_angle other
      return result unless result.nil?
    end

    if other.is_a?(Complex)
      r = abs
      theta = arg
      log_r = Math.log(r)
      nr = Math.exp(other.real * log_r - other.imaginary * theta)
      ntheta = theta * other.real + other.imaginary * log_r
      Primitive.send(Complex, :polar, nr, ntheta)
    elsif Primitive.rb_builtin_is_fixnum(other)
      base = self
      n = other
      if n < 0
        base = Primitive.rb_complex_raw(1, 0) / self
        n = -n
      end
      xr = base.real
      xi = base.imaginary
      z = base
      n -= 1
      while n != 0
        while n.even?
          xr, xi = xr * xr - xi * xi, 2 * xr * xi
          n >>= 1
        end
        z = comp_mul(z.real, z.imaginary, xr, xi)
        n -= 1
      end
      z
    elsif other.is_a?(Numeric) && other.real?
      warn "in a**b, b may be too big", uplevel: 0 if other.is_a?(Integer)
      Primitive.send(Complex, :polar, abs ** other, arg * other)
    else
      coerce_bin other, :**
    end
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    if other.is_a?(Complex)
      @real == other.real && @imaginary == other.imaginary
    elsif other.is_a?(Numeric) && other.real?
      @real == other && @imaginary == 0
    else
      other == self
    end
  end

  # Only a Complex on the real line orders, against another real.
  #: (untyped) -> Integer?
  def <=> other
    return nil unless @imaginary.is_a?(Integer) && @imaginary == 0
    if other.is_a?(Complex)
      @real <=> other.real if other.imaginary.is_a?(Integer) && other.imaginary == 0
    elsif other.is_a?(Numeric)
      @real <=> other
    end
  end

  # @frozen
  #: (untyped) -> [Complex, Complex]
  def coerce other
    if other.is_a?(Complex)
      [other, self]
    elsif other.is_a?(Numeric) && other.real?
      [Primitive.rb_complex_raw(other, 0), self]
    else
      raise TypeError, "#{other.class} can't be coerced into Complex"
    end
  end

  # @frozen
  #: () -> Integer
  def hash
    [@real, @imaginary].hash
  end

  # @frozen
  #: (untyped) -> bool
  def eql? other
    other.is_a?(Complex) && @real.class == other.real.class &&
      @imaginary.class == other.imaginary.class && self == other
  end

  #: () -> Complex
  def -@
    Primitive.rb_complex_raw(-@real, -@imaginary)
  end

  # @frozen
  #: () -> Complex
  def conjugate
    Primitive.rb_complex_raw(@real, -@imaginary)
  end

  alias conj conjugate

  # Exact when a part is zero, as CRuby's `rb_complex_abs`.
  # @frozen
  #: () -> Numeric
  def abs
    if @real == 0
      a = @imaginary.abs
      @real.is_a?(Float) ? a.to_f : a
    elsif @imaginary == 0
      a = @real.abs
      @imaginary.is_a?(Float) ? a.to_f : a
    else
      Math.sqrt((@real * @real + @imaginary * @imaginary).to_f)
    end
  end

  alias magnitude abs

  # @frozen
  #: () -> Numeric
  def abs2
    @real * @real + @imaginary * @imaginary
  end

  # @frozen
  #: (?untyped) -> bool
  def real?
    false
  end

  # @frozen
  #: () -> bool
  def finite?
    @real.finite? && @imaginary.finite?
  end

  # @frozen
  #: () -> nil
  def infinite?
    @real.infinite? || @imaginary.infinite? ? 1 : nil
  end

  # @frozen
  #: () -> Complex
  def numerator
    self * denominator
  end

  # @frozen
  #: () -> Integer
  def denominator
    @real.denominator.lcm(@imaginary.denominator)
  end

  # @frozen
  #: () -> Complex
  def to_c
    self
  end

  # @frozen
  #: () -> Integer
  def to_i
    real_part("Integer").to_i
  end

  # @frozen
  #: () -> Float
  def to_f
    real_part("Float").to_f
  end

  # @frozen
  #: () -> Rational
  def to_r
    # Unlike the other conversions, a Float zero imaginary part is fine here.
    unless @imaginary.is_a?(Float) ? @imaginary.zero? : @imaginary == 0
      raise RangeError, "can't convert #{self} into Rational"
    end
    @real.to_r
  end

  # @frozen
  #: (?Numeric?) -> Rational
  def rationalize eps = nil
    real_part("Rational").rationalize(eps)
  end

  # @frozen
  #: () -> String
  def to_s
    format_parts(@real.to_s, @imaginary.abs.to_s).freeze
  end

  # @frozen
  #: () -> String
  def inspect
    "(#{format_parts @real.inspect, @imaginary.abs.inspect})"
  end

  private

  # @frozen
  #: (untyped, Symbol) -> Complex
  def coerce_bin other, op
    unless Primitive.rb_respond_to(other, :coerce)
      desc = other.nil? || other == true || other == false ? other.inspect : other.class
      raise TypeError, "#{desc} can't be coerced into Complex"
    end
    a, b = other.coerce(self)
    a.__send__(op, b)
  end

  # CRuby's `comp_mul`: a zero part times a finite Float stays a signed zero
  # instead of becoming NaN when the other factor is infinite.
  # @frozen
  #: (Numeric, Numeric, Numeric, Numeric) -> Complex
  def comp_mul ar, ai, br, bi
    arz = ar == 0
    aiz = ai == 0
    brz = br == 0
    biz = bi == 0
    Primitive.rb_complex_raw(
      safe_mul(ar, br, arz, brz) - safe_mul(ai, bi, aiz, biz),
      safe_mul(ar, bi, arz, biz) + safe_mul(ai, br, aiz, brz)
    )
  end

  # @frozen
  #: (Numeric, Numeric, bool, bool) -> Numeric
  def safe_mul a, b, az, bz
    a = a < 0 ? -1.0 : 1.0 if !az && bz && a.is_a?(Float) && !a.nan?
    b = b < 0 ? -1.0 : 1.0 if !bz && az && b.is_a?(Float) && !b.nan?
    a * b
  end

  # CRuby's `complex_pow_for_special_angle`: on an axis or a diagonal the
  # power is exact, nil anywhere else.
  # @frozen
  #: (Integer) -> Complex?
  def pow_for_special_angle other
    if @imaginary == 0
      x = @real
      dir = 0
    elsif @real == 0
      x = @imaginary
      dir = 2
    elsif @real == @imaginary
      x = @real
      dir = 1
    elsif @real == -@imaginary
      x = @imaginary
      dir = 3
    else
      return nil
    end
    if x < 0
      x = -x
      dir += 4
    end
    if dir.even?
      zx = x ** other
    else
      zx = (2 * x * x) ** (other / 2)
      zx *= x if other.odd?
    end
    # The (real, imag) signs of each of the eight directions.
    z_dir = (dir * other) % 8
    Primitive.rb_complex_raw(
      special_part(zx, [1, 1, 0, -1, -1, -1, 0, 1][z_dir]),
      special_part(zx, [0, 1, 1, 1, 0, -1, -1, -1][z_dir])
    )
  end

  # @frozen
  #: (Numeric, Integer) -> Numeric
  def special_part zx, sign
    if sign > 0
      zx
    elsif sign < 0
      -zx
    elsif zx.is_a?(Float)
      0.0
    elsif zx.is_a?(Rational)
      Primitive.rb_rational_raw(0, 1)
    else
      0
    end
  end

  # CRuby's `rb_rational_canonicalize`: a whole Rational is an Integer.
  # @frozen
  #: (untyped) -> Numeric
  def canonical x
    x.is_a?(Rational) && x.denominator == 1 ? x.numerator : x
  end

  # CRuby's `f_format`: a `*` before the `i` when the imaginary part does not
  # end in a digit, which is how `(1+(2/1)*i)` reads.
  # @frozen
  #: (Numeric, Numeric) -> String
  def format_parts re, im
    neg = if @imaginary.is_a?(Float)
      !@imaginary.nan? && (@imaginary < 0.0 || (@imaginary.zero? && 1.0 / @imaginary < 0.0))
    else
      @imaginary < 0
    end
    sign = neg ? "-" : "+"
    star = im.end_with?("0", "1", "2", "3", "4", "5", "6", "7", "8", "9") ? "" : "*"
    "#{re}#{sign}#{im}#{star}i"
  end

  # Only an exact zero imaginary part converts; `Complex(1, 0.0)` is still off
  # the real line as far as CRuby is concerned.
  # @frozen
  #: (untyped) -> Numeric
  def real_part into
    if @imaginary.is_a?(Float) || @imaginary != 0
      raise RangeError, "can't convert #{self} into #{into}"
    end
    @real
  end

  # @frozen
  #: () -> Array[Numeric]
  def marshal_dump
    [@real, @imaginary]
  end

  # @frozen
  #: (Array[Numeric]) -> Complex
  def marshal_load a
    Primitive.rb_check_frozen(self)
    raise ArgumentError, "wrong number of arguments" unless a.is_a?(Array) && a.size == 2
    @real = canonical(a[0])
    @imaginary = canonical(a[1])
    freeze
  end
end

class Numeric
  # @rbs!
  #   def magnitude: () -> Numeric
  #   def angle: () -> (Integer | Float)
  #   def phase: () -> (Integer | Float)
  #   def imag: () -> Integer
  #   def rect: () -> [self, Integer]
  #   def conj: () -> self

  # @frozen
  #: () -> Numeric
  def abs
    Primitive.send(self, :<, 0) ? Primitive.send(self, :-@) : self
  end
  alias magnitude abs

  # @frozen
  #: () -> (Integer | Float)
  def arg
    Primitive.send(self, :<, 0) ? Math::PI : 0
  end
  alias angle arg
  alias phase arg

  # @frozen
  #: () -> bool
  def real?
    true
  end

  # @frozen
  #: () -> self
  def real
    self
  end

  # @frozen
  #: () -> self
  def +@
    self
  end

  # @frozen
  #: () -> Integer
  def imaginary
    0
  end

  # @frozen
  alias imag imaginary

  # @frozen
  #: () -> [self, Integer]
  def rectangular
    [self, 0]
  end

  # @frozen
  alias rect rectangular

  # @frozen
  #: () -> Complex
  def i
    Primitive.rb_complex_raw(0, self)
  end

  # @frozen
  #: () -> Complex
  def to_c
    Primitive.rb_complex_raw(self, 0)
  end

  # @frozen
  #: () -> self
  def conjugate
    self
  end

  # @frozen
  alias conj conjugate

  # @frozen
  #: () -> Numeric
  def abs2
    Primitive.send(self, :*, self)
  end

  # @frozen
  #: () -> bool
  def integer?
    false
  end

  # @frozen
  #: () -> bool
  def finite?
    true
  end

  # @frozen
  #: () -> nil
  def infinite?
    nil
  end
end

class Integer
  # @frozen
  #: () -> bool
  def integer?
    true
  end
end

module Kernel
  # @frozen
  #: (untyped, ?untyped, ?exception: bool) -> untyped
  def Complex real, imag = (imag_omitted = true; nil), exception: true
    unless exception == true || exception == false
      raise ArgumentError, "expected true or false as exception: #{exception.inspect}"
    end
    if real.nil? || (!imag_omitted && imag.nil?)
      return nil unless exception
      raise TypeError, "can't convert nil into Complex"
    end
    if Primitive.rb_builtin_is_string(real)
      if exception
        real = Primitive.send(Complex, :parse, real)
      else
        real = begin
          Primitive.send(Complex, :parse, real)
        rescue ArgumentError
          return nil
        end
      end
    end
    if !imag_omitted && Primitive.rb_builtin_is_string(imag)
      if exception
        imag = Primitive.send(Complex, :parse, imag)
      else
        imag = begin
          Primitive.send(Complex, :parse, imag)
        rescue ArgumentError
          return nil
        end
      end
    end
    if real.is_a?(Complex) && !real.imaginary.is_a?(Float) && real.imaginary == 0
      real = real.real
    end
    if !imag_omitted && imag.is_a?(Complex) && !imag.imaginary.is_a?(Float) && imag.imaginary == 0
      imag = imag.real
    end
    if real.is_a?(Complex) && (imag_omitted || (!imag.is_a?(Float) && imag == 0))
      return real
    end
    if imag_omitted
      return real if real.is_a?(Numeric) && !real.real?
      unless real.is_a?(Numeric)
        sentinel = Object.new
        if exception
          res = Primitive.rb_check_funcall(real, :to_c, sentinel)
          if sentinel.equal?(res)
            desc = real == true || real == false ? real.inspect : real.class
            raise TypeError, "can't convert #{desc} into Complex"
          end
          return res if res.is_a?(Complex)
          desc = res.nil? || res == true || res == false ? res.inspect : res.class
          raise TypeError, "can't convert #{real.class} into Complex (#{real.class}#to_c gives #{desc})"
        else
          begin
            res = Primitive.rb_check_funcall(real, :to_c, sentinel)
            return res if !sentinel.equal?(res) && res.is_a?(Complex)
          rescue StandardError
          end
          return nil
        end
      end
      return Primitive.rb_complex_raw(real, 0)
    else
      if real.is_a?(Numeric) && imag.is_a?(Numeric) && (!real.real? || !imag.real?)
        return real + imag * Complex::I
      end
      if !exception && !imag.is_a?(Integer) && !imag.is_a?(Float) && !imag.is_a?(Rational)
        return nil
      end
      raise TypeError, "not a real" unless real.is_a?(Numeric) && real.real? && imag.is_a?(Numeric) && imag.real?
      Primitive.rb_complex_raw(real, imag)
    end
  end
  module_function :Complex
end

# After the Numeric section above, which defines Numeric#i.
class Complex
  undef_method :%, :<, :<=, :>, :>=, :between?, :clamp, :div, :divmod, :floor, :ceil,
    :modulo, :remainder, :round, :step, :truncate, :i, :positive?, :negative?
end
