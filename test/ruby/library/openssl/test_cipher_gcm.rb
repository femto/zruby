# frozen_string_literal: true

require_relative "../../helper"
require "openssl"

class TestCipherGcm < ZRuby::TestCase
  IV = ("i" * 12).b
  # From OpenSSL: "secret message" with additional data "header", and the tag
  # without any additional data.
  VECTORS = {
    "aes-128-gcm" => ["k" * 16, "6e81457979c9c1297e0417b09676", "abaa9160f61b9b388fe246b423c3d533", "75b70fc49daa19053c5eb5e2e5b98c7d"],
    "aes-256-gcm" => ["k" * 32, "a9e19b06578c81699e279219fc72", "b56135c65d4803c76d9e8573820e200b", "cb094a0ad14350750f6a82e84134d689"],
  }

  def cipher(name, key, mode)
    c = OpenSSL::Cipher.new(name).public_send(mode)
    c.key = key.b
    c.iv = IV
    c
  end

  def seal(name, key, plain, *aad)
    c = cipher(name, key, :encrypt)
    aad.each { |a| c.auth_data = a }
    [c.update(plain) + c.final, c.auth_tag]
  end

  def open(name, key, data, tag, aad)
    c = cipher(name, key, :decrypt)
    c.auth_tag = tag
    c.auth_data = aad
    c.update(data) + c.final
  end

  def test_matches_openssl
    VECTORS.each do |name, (key, ct, tag, bare_tag)|
      data, got = seal(name, key, "secret message", "header")
      assert_equal [ct, tag], [data.unpack1("H*"), got.unpack1("H*")], name
      assert_equal bare_tag, seal(name, key, "secret message")[1].unpack1("H*"), name
      assert_equal "secret message", open(name, key, [ct].pack("H*"), [tag].pack("H*"), "header"), name
    end
  end

  def test_auth_data_assignments_add_up
    VECTORS.each do |name, (key, _, tag)|
      assert_equal tag, seal(name, key, "secret message", "head", "er")[1].unpack1("H*"), name
    end
  end

  def test_a_truncated_tag_verifies
    VECTORS.each do |name, (key, ct, tag)|
      data = [ct].pack("H*")
      short = [tag].pack("H*").byteslice(0, 12)
      assert_equal "secret message", open(name, key, data, short, "header"), name
      bad = short.dup
      bad.setbyte(0, bad.getbyte(0) ^ 1)
      assert_raise(OpenSSL::Cipher::CipherError) { open(name, key, data, bad, "header") }
      full_bad = [tag].pack("H*")
      full_bad.setbyte(0, full_bad.getbyte(0) ^ 1)
      assert_raise(OpenSSL::Cipher::CipherError) { open(name, key, data, full_bad, "header") }
    end
  end

  def test_misuse_raises
    key = VECTORS["aes-128-gcm"][0]
    c = cipher("aes-128-gcm", key, :encrypt)
    c.update("x")
    assert_raise(OpenSSL::Cipher::CipherError) { c.auth_data = "late" }
    assert_raise(OpenSSL::Cipher::CipherError) { c.auth_tag = "x" * 16 }
    c.final
    assert_equal 16, c.auth_tag(nil).bytesize
  end
end
