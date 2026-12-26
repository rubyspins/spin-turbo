# frozen_string_literal: true

# Live-updating Notes app on Road + SpinTurbo.
# Runs on CRuby (`ruby -Ilib examples/notes.rb`) and compiles natively with Spinel.
#
#   SESSION_SECRET=$(openssl rand -hex 32) ruby -Ilib examples/notes.rb
#   WORKERS=2 SESSION_SECRET=$(openssl rand -hex 32) ./notes
require "json"
require "road"
require "road/session"
require "road/server"
require "spin_turbo"

SECRET = ENV.fetch("SESSION_SECRET") # 32 bytes or more: openssl rand -hex 32
STORE_PATH = ENV.fetch("NOTES_FILE", "notes.json")

module NotesStore
  def self.all
    return [] unless File.exist?(STORE_PATH)

    File.open(STORE_PATH, "r") do |f|
      f.flock(File::LOCK_SH)
      raw = f.read.to_s
      raw.empty? ? [] : JSON.parse(raw)
    end
  end

  def self.mutate
    File.open(STORE_PATH, File::RDWR | File::CREAT, 0o644) do |f|
      f.flock(File::LOCK_EX)
      raw = f.read.to_s
      list = raw.empty? ? [] : JSON.parse(raw)
      result = yield(list)
      f.rewind
      f.write(JSON.generate(list))
      f.truncate(f.pos)
      result
    end
  end

  def self.add(body)
    mutate do |list|
      next_id = list.empty? ? 1 : list.map { |n| n["id"].to_i }.max + 1
      note = { "id" => next_id, "body" => body }
      list << note
      note
    end
  end

  def self.remove(id)
    mutate { |list| list.reject! { |n| n["id"].to_i == id } }
  end
end

class NotesCable < SpinTurbo::Connection
  def allow_stream?(stream)
    stream == "notes"
  end
end

class NotesApp < Road
  sessions secret: SECRET, cookie: "notes.session"
  method_override
  csrf_protection
  default_headers "content-security-policy" => "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self' ws: wss:"

  mount "/spin-turbo", SpinTurbo::Assets

  def self.render_note(note, csrf: "")
    id = note["id"].to_i
    %(<li id="note_#{id}"><span>#{Road.h(note["body"].to_s)}</span> ) +
      %(<form method="post" action="/notes/#{id}">) +
      %(<input type="hidden" name="_method" value="delete">) +
      %(<input type="hidden" name="_csrf" value="#{Road.h(csrf)}">) +
      %(<button type="submit">Delete</button></form></li>)
  end

  def self.render_page(drive: true, error: nil, catch_up: false)
    token = csrf_token
    items = NotesStore.all.map { |n| render_note(n, csrf: token) }.join("\n")
    err = error ? %(<p id="form_error">#{Road.h(error)}</p>) : ""
    <<~HTML
      <!DOCTYPE html>
      <html>
      <head>
        <meta charset="utf-8">
        <meta name="csrf-token" content="#{Road.h(token)}">
        <title>Notes</title>
        #{SpinTurbo.script_tag(drive: drive, refresh_on_reconnect: catch_up)}
      </head>
      <body data-worker-pid="#{Process.pid}">
        <h1>Notes</h1>
        #{SpinTurbo.stream_from("notes", secret: SECRET)}
        #{err}
        <form id="new_note" method="post" action="/notes">
          <input type="hidden" name="_csrf" value="#{Road.h(token)}">
          <input id="note_body" name="body" placeholder="Write a note">
          <button type="submit">Add</button>
        </form>
        <ul id="notes">#{items}</ul>
        <p><a id="about_link" href="/about">About</a></p>
      </body>
      </html>
    HTML
  end

  get "/cable" do
    set_header "x-worker-pid", Process.pid.to_s
    SpinTurbo.cable(NotesCable.new(secret: SECRET))
  end

  get "/" do
    set_header "x-worker-pid", Process.pid.to_s
    html render_page(drive: true)
  end

  get "/streams-only" do
    set_header "x-worker-pid", Process.pid.to_s
    html render_page(drive: false)
  end

  get "/catch-up" do
    html render_page(catch_up: true)
  end

  get "/about" do
    html <<~HTML
      <!DOCTYPE html>
      <html>
      <head>
        <meta charset="utf-8">
        <title>About</title>
        #{SpinTurbo.script_tag}
      </head>
      <body><h1 id="about_heading">About</h1><a href="/">Back</a></body>
      </html>
    HTML
  end

  post "/notes" do
    set_header "x-worker-pid", Process.pid.to_s
    text = params["body"].to_s.strip
    if text.empty?
      status 422
      html render_page(drive: true, error: "Note cannot be blank")
    else
      note = NotesStore.add(text)
      SpinTurbo.broadcast_append("notes", target: "notes", html: render_note(note))
      redirect "/", 303
    end
  end

  delete "/notes/:id" do |id|
    set_header "x-worker-pid", Process.pid.to_s
    NotesStore.remove(id.to_i)
    SpinTurbo.broadcast_remove("notes", target: "note_#{id.to_i}")
    redirect "/", 303
  end
end

Road::Server.from_env(NotesApp.handler).run
