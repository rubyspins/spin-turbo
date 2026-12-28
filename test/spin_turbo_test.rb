# frozen_string_literal: true

require "json"
require "openssl"
require "road/session"
require "road/signed"
require "spin_turbo"

SECRET = "a-test-secret-that-is-at-least-32-bytes-long!"
OTHER_SECRET = "a-different-secret-also-at-least-32-bytes-long!"

class FakeSocket
  attr_reader :sent, :closed_code

  def initialize
    @sent = []
    @handles = []
    @closed_code = nil
  end

  def send_text(text)
    @sent << text
    nil
  end

  def send_shared(frame)
    raw = frame.frame
    b2 = raw.getbyte(1).to_i & 0x7f
    offset = if b2 < 126
               2
             elsif b2 == 126
               4
             else
               10
             end
    @sent << raw.byteslice(offset, raw.bytesize - offset).force_encoding(Encoding::UTF_8)
    nil
  end

  def every(_seconds) = nil

  def closed? = !@closed_code.nil?

  def close(code = 1000)
    @closed_code = code
    @handles.each { |h| Road::BROADCAST.unsubscribe(h.channel, h) }
    @handles.clear
    nil
  end

  def subscribe(channel, &block)
    handle = Road::Broadcast::Subscription.new(channel, self, block)
    Road::BROADCAST.subscribe(channel, handle)
    @handles << handle
    handle
  end

  def unsubscribe(handle)
    Road::BROADCAST.unsubscribe(handle.channel, handle)
    @handles.delete(handle)
    nil
  end
end

class RestrictedConnection < SpinTurbo::Connection
  def initialize(secret:, allowed:)
    super(secret:)
    @allowed = allowed
  end

  def allow_stream?(stream) = @allowed.include?(stream)
end

class TestApp < Road
  mount "/spin-turbo", SpinTurbo::Assets

  get "/cable" do
    SpinTurbo.cable(secret: SECRET)
  end

  get "/cable_explicit" do
    SpinTurbo.cable(secret: SECRET, origin: ["https://a.example", "https://b.example"])
  end

  post "/items" do
    if SpinTurbo.turbo_stream?(req)
      SpinTurbo.stream_response([
                                  SpinTurbo.action("append", target: "items", html: "<li>One</li>"),
                                  SpinTurbo.action("update", target: "count", html: "1")
                                ])
    else
      redirect "/items", 303
    end
  end
end

failures = 0

check = lambda do |label, actual, expected|
  ok = actual == expected
  failures += 1 unless ok
  puts "#{ok ? "ok  " : "FAIL"} #{label}: #{actual.inspect}#{" (expected #{expected.inspect})" unless ok}"
end

check_raises = lambda do |label, error_class, &block|
  raised = nil
  begin
    block.call
  rescue StandardError => e
    raised = e
  end
  ok = raised.is_a?(error_class)
  failures += 1 unless ok
  puts "#{ok ? "ok  " : "FAIL"} #{label}: #{raised ? raised.class : "no error"}"
end

# 1. Signing round-trip and security isolation
signed_ascii = SpinTurbo.sign_stream("articles:42:comments", secret: SECRET)
check.call("verify ascii", SpinTurbo.verify_stream(signed_ascii, secret: SECRET), "articles:42:comments")

signed_unicode = SpinTurbo.sign_stream("room:ルビー:1", secret: SECRET)
check.call("verify unicode", SpinTurbo.verify_stream(signed_unicode, secret: SECRET), "room:ルビー:1")

check.call("forged sig", SpinTurbo.verify_stream("#{signed_ascii}x", secret: SECRET), nil)
check.call("flipped payload", SpinTurbo.verify_stream("X#{signed_ascii[1..]}", secret: SECRET), nil)
check.call("cut token", SpinTurbo.verify_stream(signed_ascii[0, signed_ascii.length / 2], secret: SECRET), nil)
check.call("no separator", SpinTurbo.verify_stream("abc123", secret: SECRET), nil)
check.call("empty token", SpinTurbo.verify_stream("", secret: SECRET), nil)
check.call("nil token", SpinTurbo.verify_stream(nil, secret: SECRET), nil)
check.call("foreign secret", SpinTurbo.verify_stream(signed_ascii, secret: OTHER_SECRET), nil)

cookies = Road::SignedCookies.new(SECRET, "app.session", nil, false)
stream_as_session = SpinTurbo.sign_stream('{"session_id":"1"}', secret: SECRET).sub("--", ".")
check.call("stream sig refused as session cookie", cookies.decode(stream_as_session), nil)

session_cookie = cookies.encode('{"session_id":"1"}')
cookie_as_stream = session_cookie.sub(".", "--")
check.call("session cookie refused as stream sig", SpinTurbo.verify_stream(cookie_as_stream, secret: SECRET), nil)

generic_signer = Road::Signed.new(SECRET)
generic_token = generic_signer.generate("articles:1", SpinTurbo::Signer::PURPOSE)
check.call("generic Road::Signed refused", SpinTurbo.verify_stream(generic_token, secret: SECRET), nil)

other_purpose_signer = Road::Signed.new(SECRET, salt: SpinTurbo::Signer::SALT)
other_purpose_token = other_purpose_signer.generate("articles:1", "other_purpose")
check.call("other purpose refused", SpinTurbo.verify_stream(other_purpose_token, secret: SECRET), nil)

check_raises.call("short secret raises", ArgumentError) { SpinTurbo::Signer.new("too-short") }
check_raises.call("empty stream raises", ArgumentError) { SpinTurbo.sign_stream("", secret: SECRET) }
check_raises.call("newline stream raises", ArgumentError) { SpinTurbo.sign_stream("a\nb", secret: SECRET) }
check_raises.call("nul stream raises", ArgumentError) { SpinTurbo.sign_stream("a\0b", secret: SECRET) }

# 2. stream_from and action escaping
tag = SpinTurbo.stream_from("articles:42", secret: SECRET)
check.call("stream_from element", tag.start_with?('<turbo-cable-stream-source channel="Turbo::StreamsChannel" signed-stream-name="') && tag.end_with?('"></turbo-cable-stream-source>'), true)

escaped_channel = SpinTurbo.stream_from("articles:42", secret: SECRET, channel: 'Bad" onclick="x<script>')
check.call("stream_from escapes channel", escaped_channel.include?('channel="Bad&quot; onclick=&quot;x&lt;script&gt;"'), true)

escaped_action = SpinTurbo.action('append" x="1', target: 'id" onmouseover="y<1>', html: "<b>ok</b>")
check.call("action escapes action and target", escaped_action, '<turbo-stream action="append&quot; x=&quot;1" target="id&quot; onmouseover=&quot;y&lt;1&gt;"><template><b>ok</b></template></turbo-stream>')
check.call("remove omits template", SpinTurbo.action("remove", target: "item_1"), '<turbo-stream action="remove" target="item_1"></turbo-stream>')
check.call("refresh omits target and template", SpinTurbo.action("refresh"), '<turbo-stream action="refresh"></turbo-stream>')
check_raises.call("empty action raises", ArgumentError) { SpinTurbo.action("") }

# 3. Connection authorization, rejection, and all 8 broadcasts
sock = FakeSocket.new
conn = RestrictedConnection.new(secret: SECRET, allowed: ["room:1"])
conn.opened(sock)
check.call("welcome sent", JSON.parse(sock.sent.last)["type"], "welcome")

valid_id = JSON.generate({ "channel" => SpinTurbo::CHANNEL, "signed_stream_name" => SpinTurbo.sign_stream("room:1", secret: SECRET) })
conn.received(sock, JSON.generate({ "command" => "subscribe", "identifier" => valid_id }))
check.call("authorized stream confirmed", JSON.parse(sock.sent.last)["type"], "confirm_subscription")

denied_id = JSON.generate({ "channel" => SpinTurbo::CHANNEL, "signed_stream_name" => SpinTurbo.sign_stream("room:2", secret: SECRET) })
conn.received(sock, JSON.generate({ "command" => "subscribe", "identifier" => denied_id }))
check.call("unauthorized stream rejected", JSON.parse(sock.sent.last)["type"], "reject_subscription")

forged_id = JSON.generate({ "channel" => SpinTurbo::CHANNEL, "signed_stream_name" => "forged--token" })
conn.received(sock, JSON.generate({ "command" => "subscribe", "identifier" => forged_id }))
check.call("forged stream rejected", JSON.parse(sock.sent.last)["type"], "reject_subscription")

wrong_chan_id = JSON.generate({ "channel" => "OtherChannel", "signed_stream_name" => SpinTurbo.sign_stream("room:1", secret: SECRET) })
conn.received(sock, JSON.generate({ "command" => "subscribe", "identifier" => wrong_chan_id }))
check.call("wrong channel rejected", JSON.parse(sock.sent.last)["type"], "reject_subscription")

SpinTurbo.broadcast_append("room:1", target: "list", html: "<p>a</p>")
check.call("broadcast append", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="append" target="list"><template><p>a</p></template></turbo-stream>')

SpinTurbo.broadcast_prepend("room:1", target: "list", html: "<p>p</p>")
check.call("broadcast prepend", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="prepend" target="list"><template><p>p</p></template></turbo-stream>')

SpinTurbo.broadcast_before("room:1", target: "el", html: "<p>b</p>")
check.call("broadcast before", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="before" target="el"><template><p>b</p></template></turbo-stream>')

SpinTurbo.broadcast_after("room:1", target: "el", html: "<p>af</p>")
check.call("broadcast after", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="after" target="el"><template><p>af</p></template></turbo-stream>')

SpinTurbo.broadcast_replace("room:1", target: "el", html: "<p>r</p>")
check.call("broadcast replace", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="replace" target="el"><template><p>r</p></template></turbo-stream>')

SpinTurbo.broadcast_update("room:1", target: "el", html: "<p>u</p>")
check.call("broadcast update", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="update" target="el"><template><p>u</p></template></turbo-stream>')

SpinTurbo.broadcast_remove("room:1", target: "el")
check.call("broadcast remove", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="remove" target="el"></turbo-stream>')

SpinTurbo.broadcast_refresh("room:1")
check.call("broadcast refresh", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="refresh"></turbo-stream>')

SpinTurbo.broadcast_refresh("room:1", request_id: 'a"b')
check.call("refresh names its request", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="refresh" request-id="a&quot;b"></turbo-stream>')

long = "雪" * 5000
SpinTurbo.broadcast_append("room:1", target: "list", html: long)
check.call("15 KB broadcast arrives whole", JSON.parse(sock.sent.last)["message"].include?(long), true)

saved_err = $stderr.dup
$stderr.reopen(File::NULL)
begin
  SpinTurbo.broadcast_append("room:1", target: "list", html: "x" * 70_000)
ensure
  $stderr.reopen(saved_err)
  saved_err.close
end
check.call("over the limit becomes a refresh", JSON.parse(sock.sent.last)["message"], '<turbo-stream action="refresh"></turbo-stream>')

before_count = sock.sent.length
conn.received(sock, JSON.generate({ "command" => "unsubscribe", "identifier" => valid_id }))
SpinTurbo.broadcast_append("room:1", target: "list", html: "<p>ignored</p>")
check.call("unsubscribed receives nothing", sock.sent.length, before_count)
conn.closed(sock)

# 3b. Custom publisher (e.g. spin-cast) replaces Road.broadcast and resets cleanly with nil
class RecordingPublisher
  attr_reader :calls

  def initialize = @calls = []

  def call(channel, element)
    @calls << [channel, element]
    7
  end
end

check_raises.call("invalid publisher raises", ArgumentError) { SpinTurbo.publisher = "not-callable" }
lambda_calls = []
SpinTurbo.publisher = lambda { |ch, el|
  lambda_calls << "#{ch}|#{el}"
  3
}
check.call("lambda publisher return", SpinTurbo.broadcast_append("room:1", target: "list", html: "<p>pub</p>"), 3)
check.call("lambda publisher captured", lambda_calls, ['turbo:room:1|<turbo-stream action="append" target="list"><template><p>pub</p></template></turbo-stream>'])

rec = RecordingPublisher.new
SpinTurbo.publisher = rec
check.call("object publisher return", SpinTurbo.broadcast_remove("room:1", target: "item_1"), 7)
check.call("object publisher captured", rec.calls, [["turbo:room:1", '<turbo-stream action="remove" target="item_1"></turbo-stream>']])
SpinTurbo.publisher = ->(_ch, _el) { :queued }
check.call("publisher without a count", SpinTurbo.broadcast_remove("room:1", target: "item_1"), 0)
SpinTurbo.publisher = nil
again = FakeSocket.new
conn2 = RestrictedConnection.new(secret: SECRET, allowed: ["room:1"])
conn2.opened(again)
conn2.received(again, JSON.generate({ "command" => "subscribe", "identifier" => valid_id }))
SpinTurbo.broadcast_remove("room:1", target: "item_1")
check.call("nil restores Road.broadcast", again.sent.last.to_s.include?("item_1"), true)
conn2.closed(again)

# 4. Origin checking, form responses, and compiled-in assets
def http_call(app, method, path, headers: {}, body: "")
  raw_head = headers.map { |k, v| "#{k}: #{v}" }.join("\r\n")
  out = +""
  app.serve(method, path, "", raw_head, body, out)
  head_str, resp_body = out.split("\r\n\r\n", 2)
  lines = head_str.split("\r\n")
  status = lines[0].split(" ", 3)[1].to_i
  resp_headers = {}
  lines[1..].each do |line|
    colon = line.index(":")
    next unless colon

    resp_headers[line[0, colon].strip.downcase] = line[(colon + 1)..].strip
  end
  [status, resp_headers, resp_body.to_s]
end

st_bad_origin, = http_call(TestApp, "GET", "/cable", headers: { "Host" => "example.test", "Origin" => "https://evil.example" })
check.call("cross-origin cable 403", st_bad_origin, 403)

st_bad_port, = http_call(TestApp, "GET", "/cable", headers: { "Host" => "example.test:3000", "Origin" => "http://example.test:9999" })
check.call("cross-port cable 403", st_bad_port, 403)

st_good_origin, = http_call(TestApp, "GET", "/cable", headers: { "Host" => "example.test:3000", "Origin" => "http://example.test:3000" })
check.call("same-origin cable upgrades", st_good_origin != 403, true)

st_https_ok, = http_call(TestApp, "GET", "/cable", headers: { "Host" => "example.test", "X-Forwarded-Proto" => "https", "Origin" => "https://example.test" })
check.call("forwarded https origin ok", st_https_ok != 403, true)

st_https_bad, = http_call(TestApp, "GET", "/cable", headers: { "Host" => "example.test", "X-Forwarded-Proto" => "https", "Origin" => "http://example.test" })
check.call("forwarded https rejects http origin", st_https_bad, 403)

st_explicit_ok, = http_call(TestApp, "GET", "/cable_explicit", headers: { "Host" => "example.test", "Origin" => "https://b.example" })
check.call("explicit allowed origin ok", st_explicit_ok != 403, true)

st_explicit_bad, = http_call(TestApp, "GET", "/cable_explicit", headers: { "Host" => "example.test", "Origin" => "https://c.example" })
check.call("explicit disallowed origin 403", st_explicit_bad, 403)

st_stream, hdr_stream, body_stream = http_call(TestApp, "POST", "/items", headers: { "Accept" => "text/vnd.turbo-stream.html, text/html" })
check.call("turbo-stream form status", st_stream, 200)
check.call("turbo-stream content-type", hdr_stream["content-type"], SpinTurbo::CONTENT_TYPE)
check.call("turbo-stream body", body_stream, "<turbo-stream action=\"append\" target=\"items\"><template><li>One</li></template></turbo-stream>\n<turbo-stream action=\"update\" target=\"count\"><template>1</template></turbo-stream>")

st_html, = http_call(TestApp, "POST", "/items", headers: { "Accept" => "text/html" })
check.call("html form redirects 303", st_html, 303)

# 5. Assets, script_tag, and Turbo checksum/version integrity
check.call("script_tag default", SpinTurbo.script_tag, %(<script type="module" src="/spin-turbo/spin-turbo-#{SpinTurbo::VERSION}-turbo-#{SpinTurbo::TURBO_VERSION}.js"></script>))
check.call("script_tag drive false", SpinTurbo.script_tag(drive: false), %(<script type="module" src="/spin-turbo/spin-turbo-#{SpinTurbo::VERSION}-turbo-#{SpinTurbo::TURBO_VERSION}.js" data-turbo-drive="false"></script>))
check.call("script_tag refresh on reconnect", SpinTurbo.script_tag(refresh_on_reconnect: true).end_with?('.js" data-refresh-on-reconnect="true"></script>'), true)
check.call("script_tag custom prefix", SpinTurbo.script_tag(prefix: '/a"b/'), %(<script type="module" src="/a&quot;b/spin-turbo-#{SpinTurbo::VERSION}-turbo-#{SpinTurbo::TURBO_VERSION}.js"></script>))

st_turbo, hdr_turbo, body_turbo = http_call(TestApp, "GET", SpinTurbo.turbo_path)
check.call("turbo asset 200", st_turbo, 200)
check.call("turbo asset content-type", hdr_turbo["content-type"], "application/javascript; charset=utf-8")
check.call("turbo asset cache-control", hdr_turbo["cache-control"], SpinTurbo::ASSET_CACHE_CONTROL)
check.call("turbo asset version banner", body_turbo.include?("Turbo #{SpinTurbo::TURBO_VERSION}"), true)
check.call("turbo asset sha256 matches", OpenSSL::Digest.hexdigest("SHA256", body_turbo), SpinTurbo::TURBO_SHA256)

st_zip, hdr_zip, body_zip = http_call(TestApp, "GET", SpinTurbo.turbo_path, headers: { "Accept-Encoding" => "gzip, br" })
check.call("turbo asset gzipped", [st_zip, hdr_zip["content-encoding"], hdr_zip["vary"], body_zip.bytesize < 35_000], [200, "gzip", "accept-encoding", true])
check.call("plain without accept-encoding", hdr_turbo["content-encoding"], nil)

st_client, hdr_client, body_client = http_call(TestApp, "GET", SpinTurbo.client_path)
check.call("client asset 200", st_client, 200)
check.call("client asset content-type", hdr_client["content-type"], "application/javascript; charset=utf-8")
check.call("client asset cache-control", hdr_client["cache-control"], SpinTurbo::ASSET_CACHE_CONTROL)
check.call("client imports turbo version", body_client.include?(%(import { Turbo, cable } from "./#{SpinTurbo.turbo_filename}";)), true)

puts "failures=#{failures}"
exit(failures == 0 ? 0 : 1)
