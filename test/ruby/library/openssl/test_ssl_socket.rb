# frozen_string_literal: true

require_relative "../../helper"
require "openssl"
require "socket"

class TestSSLSocket < ZRuby::TestCase
  def test_collecting_while_the_handshake_waits
    TCPServer.open("127.0.0.1", 0) do |server|
      thread = Thread.new do
        peer = server.accept
        peer.readpartial(4096)
        GC.start
        peer.write "\x15\x03\x03\x00\x02\x02\x28".b # a fatal handshake_failure alert
        peer.close
      end
      err = assert_raise(OpenSSL::SSL::SSLError) { OpenSSL::SSL::SSLSocket.new(TCPSocket.new(*server.addr.values_at(3, 1))).connect }
      assert_match(/TlsAlert/, err.message)
      thread.join
    end
  end
end
