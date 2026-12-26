# frozen_string_literal: true

require "road"
require_relative "turbo_js"

module SpinTurbo
  DEFAULT_PREFIX = "/spin-turbo"
  ASSET_CACHE_CONTROL = "public, max-age=31536000, immutable"

  def self.turbo_filename = "turbo-#{TURBO_VERSION}.min.js"
  def self.client_filename = "spin-turbo-#{VERSION}-turbo-#{TURBO_VERSION}.js"

  def self.turbo_path(prefix: DEFAULT_PREFIX)
    "#{prefix.delete_suffix("/")}/#{turbo_filename}"
  end

  def self.client_path(prefix: DEFAULT_PREFIX)
    "#{prefix.delete_suffix("/")}/#{client_filename}"
  end

  # Module script tag that loads Turbo and the same-origin CSRF hydration hook without
  # inline scripts (works under a strict Content-Security-Policy).
  # Pass drive: false to turn off Turbo Drive while keeping Turbo Streams active.
  def self.script_tag(prefix: DEFAULT_PREFIX, drive: true)
    src = Road.h(client_path(prefix: prefix))
    if drive
      %(<script type="module" src="#{src}"></script>)
    else
      %(<script type="module" src="#{src}" data-turbo-drive="false"></script>)
    end
  end

  def self.client_js
    @client_js ||= <<~JS.freeze
      import { Turbo, cable } from "./#{turbo_filename}";

      if (
        document.querySelector('script[data-turbo-drive="false"]') ||
        document.querySelector('meta[name="turbo-drive"][content="false"]')
      ) {
        Turbo.session.drive = false;
      }

      function sameOrigin(rawUrl) {
        if (window.location.origin === "null") return false;
        try {
          return new URL(rawUrl || "", document.baseURI).origin === window.location.origin;
        } catch (_err) {
          return false;
        }
      }

      function formIsSameOrigin(form, root) {
        if (!sameOrigin(form.getAttribute("action"))) return false;
        const buttons = form.querySelectorAll("[formaction]");
        for (const btn of buttons) {
          if (!sameOrigin(btn.getAttribute("formaction"))) return false;
        }
        if (form.id) {
          const linked = root.querySelectorAll("[form][formaction]");
          for (const el of linked) {
            if (el.getAttribute("form") === form.id && !sameOrigin(el.getAttribute("formaction"))) {
              return false;
            }
          }
        }
        return true;
      }

      function hydrateCsrf(fragment) {
        const meta = document.querySelector('meta[name="csrf-token"]');
        const token = meta ? meta.getAttribute("content") : "";
        if (!token) return;
        const forms = fragment.querySelectorAll("form");
        for (const form of forms) {
          if (!formIsSameOrigin(form, fragment)) continue;
          const inputs = form.querySelectorAll('input[name="_csrf"]');
          for (const input of inputs) {
            if (!input.value) {
              input.setAttribute("value", token);
              input.value = token;
            }
          }
        }
      }

      document.addEventListener("turbo:before-stream-render", function (event) {
        const stream = event.detail && event.detail.newStream;
        const template = stream && stream.querySelector("template");
        if (template && template.content) hydrateCsrf(template.content);
      });

      export { Turbo, cable };
    JS
  end

  # Mountable Road sub-app serving the compiled-in Turbo and SpinTurbo JS modules with
  # immutable long-term caching. Works from a standalone native binary in an empty folder.
  #
  #   class App < Road
  #     mount "/spin-turbo", SpinTurbo::Assets
  #   end
  class Assets < Road
    get "/#{SpinTurbo.turbo_filename}" do
      set_header "cache-control", ASSET_CACHE_CONTROL
      res.file("application/javascript; charset=utf-8", SpinTurbo.turbo_js)
      nil
    end

    get "/#{SpinTurbo.client_filename}" do
      set_header "cache-control", ASSET_CACHE_CONTROL
      res.file("application/javascript; charset=utf-8", SpinTurbo.client_js)
      nil
    end
  end
end
