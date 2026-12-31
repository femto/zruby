# frozen_string_literal: true

# OpenSSL's digests build on the digest library, so loading OpenSSL loads it too.
require "digest"

OpenSSL = ZRuby::OpenSSL
