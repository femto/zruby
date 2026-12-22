# frozen_string_literal: true

require "digest"

module Digest
  def self.bubblebabble(str)
    s = ZRuby::OpenSSL.__coerce_str(str).b
    vowels = "aeiouy".b
    consonants = "bcdfghklmnprstvzx".b
    seed = 1
    out = +"x".b
    i = 0
    len = s.bytesize
    loop do
      if i >= len
        out << vowels[seed % 6] << "x".b << vowels[seed / 6]
        break
      end
      b1 = s.getbyte(i)
      i += 1
      out << vowels[(((b1 >> 6) & 3) + seed) % 6]
      out << consonants[(b1 >> 2) & 15]
      out << vowels[((b1 & 3) + (seed / 6)) % 6]
      if i >= len
        break
      end
      b2 = s.getbyte(i)
      i += 1
      out << consonants[(b2 >> 4) & 15]
      out << "-".b
      out << consonants[b2 & 15]
      seed = (seed * 5 + b1 * 7 + b2) % 36
    end
    out << "x".b
  end

  module Instance
    def bubblebabble
      Digest.bubblebabble(digest)
    end
  end

  class Class
    def self.bubblebabble(str, *args)
      Digest.bubblebabble(digest(str, *args))
    end
  end

  ZRuby::OpenSSL::Digest.singleton_class.class_eval do
    def bubblebabble(str, *args)
      Digest.bubblebabble(digest(str, *args))
    end
  end
end
