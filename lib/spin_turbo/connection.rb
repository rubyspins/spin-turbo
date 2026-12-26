# frozen_string_literal: true

require "road/cable"
require_relative "signer"

module SpinTurbo
  # Action Cable connection for Turbo Streams. Verifies the signed stream name and
  # asks allow_stream?(stream) before subscribing. Subclass and override allow_stream?
  # to enforce per-visitor authorization.
  class Connection < Road::Cable::Connection
    def initialize(secret:, channel: SpinTurbo::CHANNEL, ping_seconds: PING_SECONDS,
                   max_command: MAX_COMMAND, max_subscriptions: MAX_SUBSCRIPTIONS)
      super(ping_seconds: ping_seconds, max_command: max_command, max_subscriptions: max_subscriptions)
      @signer = Signer.new(secret)
      @channel = channel
    end

    # Override in a subclass to decide whether this visitor may listen to a verified stream.
    def allow_stream?(_stream) = true

    private

    def subscribed(identifier, params)
      return nil unless params["channel"] == @channel

      stream = @signer.verify(params["signed_stream_name"])
      return nil if stream.nil?
      return nil unless allow_stream?(stream)

      handle = socket.subscribe(SpinTurbo.channel_for(stream)) { |msg| deliver(identifier, msg) }
      Road::Cable::Subscription.new(@channel, handle)
    end
  end
end
