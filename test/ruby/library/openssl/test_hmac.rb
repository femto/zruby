# frozen_string_literal: true

require_relative "../../helper"
require "openssl"

class TestOpenSSLHMAC < ZRuby::TestCase
  KEY = "secret" * 8

  # ActiveSupport::MessageVerifier keeps one HMAC and signs with `hmac.dup.update(data)`.
  def test_a_copy_does_not_share_data_with_the_original
    hmac = OpenSSL::HMAC.new(KEY, "SHA1")
    expected = OpenSSL::HMAC.hexdigest("SHA1", KEY, "abc")
    assert_equal expected, hmac.dup.update("abc").hexdigest
    assert_equal expected, hmac.dup.update("abc").hexdigest
    assert_equal expected, hmac.clone.update("abc").hexdigest
    assert_equal OpenSSL::HMAC.hexdigest("SHA1", KEY, ""), hmac.hexdigest
  end
end
