# frozen_string_literal: true

require "road"
require "road/cable"
require "road/broadcast"
require_relative "spin_turbo/version"
require_relative "spin_turbo/signer"
require_relative "spin_turbo/connection"
require_relative "spin_turbo/assets"

module SpinTurbo
  CHANNEL = "Turbo::StreamsChannel"
  CONTENT_TYPE = "text/vnd.turbo-stream.html; charset=utf-8"

  @init_count = (@init_count || 0) + 1
  @publisher = nil

  def self.init_count = @init_count

  def self.publisher = @publisher

  # Sets a callable (`call(channel, element)`) used by publish instead of Road.broadcast,
  # for example to reach other processes. Pass nil to restore Road.broadcast.
  def self.publisher=(callable)
    if !callable.nil? && !callable.respond_to?(:call)
      raise ArgumentError, "publisher must respond to #call or be nil"
    end

    @publisher = callable
  end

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

  # Sends one element to every page listening to stream. One too large for Road.broadcast becomes a
  # refresh: the row is already saved, so the pages can fetch what does not fit.
  def self.publish(stream, element)
    channel = channel_for(stream)
    if channel.bytesize + element.bytesize + 8 > Road::Broadcast::MAX
      warn "spin-turbo: #{element.bytesize} bytes for #{stream.inspect} is over the broadcast limit; sent a refresh instead"
      element = action("refresh")
    end
    pub = @publisher
    return Road.broadcast(channel, element) if pub.nil?

    sent = pub.call(channel, element)
    sent.is_a?(Integer) ? sent.to_i : 0
  end

  # Builds one <turbo-stream> element. Escapes action and target; html is trusted caller markup.
  def self.action(kind, target: nil, html: nil, request_id: nil)
    name = kind.to_s
    raise ArgumentError, "action must be a non-empty String" if name.empty?

    attrs = %(action="#{Road.h(name)}")
    unless target.nil?
      t = target.to_s
      attrs = %(#{attrs} target="#{Road.h(t)}") unless t.empty?
    end
    attrs = %(#{attrs} request-id="#{Road.h(request_id)}") unless request_id.nil? || request_id.empty?
    if html.nil?
      %(<turbo-stream #{attrs}></turbo-stream>)
    else
      %(<turbo-stream #{attrs}><template>#{html}</template></turbo-stream>)
    end
  end

  def self.broadcast_append(stream, target:, html:)
    publish(stream, action("append", target: target, html: html))
  end

  def self.broadcast_prepend(stream, target:, html:)
    publish(stream, action("prepend", target: target, html: html))
  end

  def self.broadcast_before(stream, target:, html:)
    publish(stream, action("before", target: target, html: html))
  end

  def self.broadcast_after(stream, target:, html:)
    publish(stream, action("after", target: target, html: html))
  end

  def self.broadcast_replace(stream, target:, html:)
    publish(stream, action("replace", target: target, html: html))
  end

  def self.broadcast_update(stream, target:, html:)
    publish(stream, action("update", target: target, html: html))
  end

  def self.broadcast_remove(stream, target:)
    publish(stream, action("remove", target: target))
  end

  # Asks every listening page to load itself again. With the request_id of the request that made the
  # change, the page that sent it does not refresh a second time.
  def self.broadcast_refresh(stream, request_id: nil)
    publish(stream, action("refresh", request_id: request_id))
  end

  # The id Turbo gives each request it makes, or nil.
  def self.request_id(req = Road.req) = req.header("x-turbo-request-id")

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
