# spin-turbo

Live page updates with [Turbo Streams](https://turbo.hotwired.dev/handbook/streams) for [Spin Road](https://github.com/rubyspins/spin-road) apps. Runs on CRuby and compiles to a native binary with Spinel. Plain Ruby, no metaprogramming, no dependency on Spinoff.

## Install

In `Gemfile`:

```ruby
gem "spin-turbo"
```

In `spin.toml` (for `spin build`):

```toml
[dependencies]
spin-turbo = { git = "https://github.com/rubyspins/spin-turbo.git" }
```

## Quickstart

Mount `SpinTurbo::Assets` (serves `turbo.min.js` and the CSRF hook directly from compiled-in memory, so a native binary needs no gem directory on disk) and `/cable`:

```ruby
require "road"
require "road/session"
require "securerandom"
require "spin_turbo"

SECRET = ENV.fetch("SESSION_SECRET") # 32+ bytes

class App < Road
  sessions secret: SECRET
  method_override
  csrf_protection

  mount "/spin-turbo", SpinTurbo::Assets

  get "/cable" do
    SpinTurbo.cable(secret: SECRET)
  end

  get "/" do
    html <<~HTML
      <!DOCTYPE html>
      <html>
      <head>
        <meta name="csrf-token" content="#{Road.h(csrf_token)}">
        #{SpinTurbo.script_tag}
      </head>
      <body>
        #{SpinTurbo.stream_from("notes", secret: SECRET)}
        <ul id="notes"></ul>
      </body>
      </html>
    HTML
  end

  post "/notes" do
    text = params["body"].to_s.strip
    if text.empty?
      status 422
      html "<p>Note cannot be blank</p>"
    else
      item = %(<li id="note_#{SecureRandom.hex(4)}">#{Road.h(text)}</li>)
      SpinTurbo.broadcast_append("notes", target: "notes", html: item)
      if SpinTurbo.turbo_stream?(req)
        SpinTurbo.stream_response(SpinTurbo.action("append", target: "notes", html: item))
      else
        redirect "/", 303
      end
    end
  end
end
```

Give each item an id. The sender gets it twice, in the answer and in the broadcast, and Turbo keeps one per id.

See [examples/notes.rb](examples/notes.rb) for a complete runnable app.

## Forms and Turbo Drive

Turbo Drive is enabled by default, matching Turbo.

- **Failed forms must answer `422`** (not `200`), and **successful forms should redirect with `303`** or answer with `SpinTurbo.stream_response(...)`. If a form submission answers `200` with plain HTML, Turbo Drive refuses the response (`Error: Form responses must redirect to another location` in the console) and leaves the page unchanged, so the visitor sees no validation errors.
- **Turn off Turbo Drive** in one line if your app only wants live streams:
  ```erb
  <%== SpinTurbo.script_tag(drive: false) %>
  ```
- **Content-Security-Policy**: `SpinTurbo.script_tag` loads a versioned ES module file (`Cache-Control: public, max-age=31536000, immutable`) with no inline scripts, so it works under `script-src 'self'`. (Turbo's progress bar injects a `<style>` element unless `<meta name="csp-nonce">` or `style-src 'unsafe-inline'` is set.)

## Authorization and security

- **Signing**: stream names are signed via `Road::Signed` with a key derived specifically for `spin-turbo.stream.v1` and purpose `"turbo_stream"`. A stream signature cannot pass as a `Road::SignedCookies` session cookie, nor the other way round.
- **Origin check**: `SpinTurbo.cable` checks the `Origin` header against the request's own origin by default and answers `403` to other origins. Behind a proxy that ends TLS, send `X-Forwarded-Proto: https`, or live updates get that 403 too. Pass `origin: "https://app.example"` (or an Array) to override.
- **Per-visitor access**: a signed stream name proves the page was given it, not that the visitor may still listen. Subclass `SpinTurbo::Connection` and override `allow_stream?`. It is asked once, when a page subscribes. To cut off someone already listening, also override Road's `alive?`, which is asked at every ping:

```ruby
class AppCable < SpinTurbo::Connection
  def initialize(secret:, user_id:)
    super(secret: secret)
    @user_id = user_id
  end

  def allow_stream?(stream)
    stream == "public" || stream == "user:#{@user_id}"
  end
end

get "/cable" do
  SpinTurbo.cable(AppCable.new(secret: SECRET, user_id: session["user_id"]))
end
```

- **Escaping**: `stream_from` and `action` escape channel names, actions, and targets. The `html:` passed to `action` and `broadcast_*` is inserted into `<template>` as-is; escape untrusted user text with `Road.h` before rendering.
- **Broadcast CSRF**: shared broadcast HTML should leave `<input type="hidden" name="_csrf" value="">` empty. The client module fills empty `_csrf` fields from `<meta name="csrf-token">` only when the form's `action` and any button `formaction` are on the page's own origin.

## Broadcasts and Spinoff models

All 8 Turbo Stream actions are supported:

- `SpinTurbo.broadcast_append(stream, target:, html:)`
- `SpinTurbo.broadcast_prepend(stream, target:, html:)`
- `SpinTurbo.broadcast_before(stream, target:, html:)`
- `SpinTurbo.broadcast_after(stream, target:, html:)`
- `SpinTurbo.broadcast_replace(stream, target:, html:)`
- `SpinTurbo.broadcast_update(stream, target:, html:)`
- `SpinTurbo.broadcast_remove(stream, target:)`
- `SpinTurbo.broadcast_refresh(stream)`

`spin-turbo` has no dependency on Spinoff. In a Spinoff 0.14+ model, broadcast from the methods that run after the commit, so nothing is sent if a transaction rolls back:

```ruby
class Comment < Spinoff::Model
  def after_create_commit
    SpinTurbo.broadcast_append("article:#{article_id}", target: "comments", html: Views.comment(comment: self))
  end

  def after_destroy_commit
    SpinTurbo.broadcast_remove("article:#{article_id}", target: "comment_#{id}")
  end
end
```

An element can be up to 64 KiB. A larger one is replaced by a refresh, with a warning in the log.

Under `Road::Server` with `WORKERS=N`, `Road.broadcast` forwards messages across worker processes automatically.

To reach pages from a separate job worker, across Puma workers, or across servers sharing a PostgreSQL database, route `SpinTurbo.publish` through [`spin-cast`](https://github.com/rubyspins/spin-cast) (or any callable taking `channel, element`):

```ruby
SpinTurbo.publisher = ->(channel, element) { SpinCast.broadcast(db, channel, element) }
```

Pass `nil` to restore the default `Road.broadcast`. Without a custom publisher, Puma broadcasts stay inside the worker that sent them and background work must run in `server.every`.

### Refreshing whole pages

`broadcast_refresh` asks each listening page to load itself again. Pass the request's id, so that the page that made the change is not refreshed twice:

```ruby
SpinTurbo.broadcast_refresh("board", request_id: SpinTurbo.request_id)
```

To change only what differs and keep the scroll position, add Turbo's own tags to the page: `<meta name="turbo-refresh-method" content="morph">` and `<meta name="turbo-refresh-scroll" content="preserve">`.

### After a lost connection

Pages reconnect by themselves, for example after a deploy, but what was sent meanwhile is gone. `script_tag(refresh_on_reconnect: true)` refreshes the page once when it is back. A form being filled in is lost, unless the page uses morphing and marks it `data-turbo-permanent`.

## Updating Turbo

`vendor/turbo/turbo.min.js` is carried unchanged from `turbo-rails` (MIT license in `vendor/turbo/MIT-LICENSE`, version in `vendor/turbo/VERSION`). To update it and regenerate the compiled-in module and checksum:

```sh
bin/update-turbo /path/to/turbo.min.js 8.0.23
```

## Not included

Stimulus works as usual, from your own files. Delivery that survives a lost connection is not offered (use `refresh_on_reconnect: true`). Cross-process delivery (separate job workers, multi-worker Puma, multiple servers) is handled by `spin-cast` via `SpinTurbo.publisher=`.

## Verify

```sh
SPINEL_ROOT=~/.cache/spin-road/spinel/darwin-arm64-... ./bin/verify
```

Use the Spinel that your Road release installs (`road setup`). Others can miscompile Road.
