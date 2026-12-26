# frozen_string_literal: true

require "road/signed"

module SpinTurbo
  # Signs and verifies Turbo stream names with a key derived from the app's secret,
  # separate from session cookies and generic Road::Signed tokens.
  class Signer
    SALT = "spin-turbo.stream.v1"
    PURPOSE = "turbo_stream"
    MIN_SECRET_BYTES = 32

    def initialize(secret)
      unless secret.is_a?(String) && secret.bytesize >= MIN_SECRET_BYTES
        raise ArgumentError, "secret must be a String of at least #{MIN_SECRET_BYTES} bytes"
      end

      @signed = Road::Signed.new(secret, salt: SALT)
    end

    def sign(stream_name)
      unless stream_name.is_a?(String) && !stream_name.empty?
        raise ArgumentError, "stream_name must be a non-empty String"
      end
      if stream_name.include?("\n") || stream_name.include?("\r") || stream_name.include?("\0")
        raise ArgumentError, "stream_name must not contain CR, LF, or NUL"
      end

      @signed.generate(stream_name, PURPOSE)
    end

    def verify(token)
      return nil unless token.is_a?(String) && !token.empty?

      value = @signed.verify(token, PURPOSE)
      value.empty? ? nil : value
    end
  end
end
