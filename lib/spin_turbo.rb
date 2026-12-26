# frozen_string_literal: true

require "road"
require "road/cable"
require_relative "spin_turbo/version"
require_relative "spin_turbo/signer"
require_relative "spin_turbo/connection"
require_relative "spin_turbo/assets"

module SpinTurbo
  CHANNEL = "Turbo::StreamsChannel"
  CONTENT_TYPE = "text/vnd.turbo-stream.html; charset=utf-8"

  @init_count = (@init_count || 0) + 1

  def self.init_count = @init_count

  def self.sign_stream(stream_name, secret:)
    Signer.new(secret).sign(stream_name)
  end

  def self.verify_stream(signed, secret:)
    Signer.new(secret).verify(signed)
  end

  def self.channel_for(stream)
    unless stream.is_a?(String) && !stream.empty?
      raise ArgumentError, "stream must be a non-empty String"
    end
    if stream.include?("\n") || stream.include?("\r") || stream.include?("\0")
      raise ArgumentError, "stream must not contain CR, LF, or NUL"
    end

    "turbo:#{stream}"
  end

  # Renders <turbo-cable-stream-source> with a purpose-scoped signed stream name.
  def self.stream_from(stream_name, secret:, channel: CHANNEL)
    signed = sign_stream(stream_name, secret: secret)
    %(<turbo-cable-stream-source channel="#{Road.h(channel)}" signed-stream-name="#{Road.h(signed)}"></turbo-cable-stream-source>)
  end

  # Builds one <turbo-stream> element. Escapes action and target; html is trusted caller markup.
  def self.action(kind, target: nil, html: nil)
    name = kind.to_s
    raise ArgumentError, "action must be a non-empty String" if name.empty?

    attrs = %(action="#{Road.h(name)}")
    unless target.nil?
      t = target.to_s
      attrs = %(#{attrs} target="#{Road.h(t)}") unless t.empty?
    end
    if html.nil?
      %(<turbo-stream #{attrs}></turbo-stream>)
    else
      %(<turbo-stream #{attrs}><template>#{html}</template></turbo-stream>)
    end
  end

  def self.broadcast_append(stream, target:, html:)
    Road.broadcast(channel_for(stream), action("append", target: target, html: html))
  end

  def self.broadcast_prepend(stream, target:, html:)
    Road.broadcast(channel_for(stream), action("prepend", target: target, html: html))
  end

  def self.broadcast_before(stream, target:, html:)
    Road.broadcast(channel_for(stream), action("before", target: target, html: html))
  end

  def self.broadcast_after(stream, target:, html:)
    Road.broadcast(channel_for(stream), action("after", target: target, html: html))
  end

  def self.broadcast_replace(stream, target:, html:)
    Road.broadcast(channel_for(stream), action("replace", target: target, html: html))
  end

  def self.broadcast_update(stream, target:, html:)
    Road.broadcast(channel_for(stream), action("update", target: target, html: html))
  end

  def self.broadcast_remove(stream, target:)
    Road.broadcast(channel_for(stream), action("remove", target: target))
  end

  def self.broadcast_refresh(stream)
    Road.broadcast(channel_for(stream), action("refresh"))
  end

  # True when the request's Accept header asks for Turbo Stream responses.
  def self.turbo_stream?(req = Road.req)
    req.header("accept").to_s.include?("text/vnd.turbo-stream.html")
  end

  # Answers a form request with text/vnd.turbo-stream.html. Accepts a String or Array of Strings.
  def self.stream_response(body, res = Road.res)
    payload = body.is_a?(Array) ? body.join("\n") : body.to_s
    res.file(CONTENT_TYPE, payload)
    nil
  end

  # The origin a browser on this request's host and scheme sends in its Origin header.
  def self.request_origin(req = Road.req)
    host = req.header("host").to_s.strip
    return "" if host.empty?

    proto = req.header("x-forwarded-proto").to_s.split(",", 2).first.to_s.strip.downcase
    scheme = (proto == "https" || proto == "http") ? proto : "http"
    "#{scheme}://#{host}"
  end

  # Upgrades a GET route to a Turbo Streams Action Cable socket, checking Origin against
  # the request's own origin by default (or an explicit String / Array of allowed Origins).
  def self.cable(connection = nil, secret: nil, origin: nil)
    handler = connection || Connection.new(secret: secret)
    allowed = origin.nil? ? request_origin(Road.req) : origin
    Road.cable(handler, origin: allowed)
  end
end
