# Changelog

## Unreleased

- `bin/strict` refuses new dynamic calls when the gem is compiled. The gem's behavior does not change.
- Needs Ruby 3.4 or later. Ruby 3.2 has reached the end of its life, and 3.3 does in March 2027.

## 0.2.2 (2026-12-31)

- The gem's files have no `# frozen_string_literal: true`: run Ruby with `--enable-frozen-string-literal` to freeze string literals, as Spinel does.

## 0.2.1 (2026-12-28)

- The code is formatted with [spin-lint](https://github.com/rubyspins/spin-lint). The gem's behavior does not change.

## 0.2.0

- `SpinTurbo.publisher=` sends broadcasts through a callable of your own instead of `Road.broadcast`, for example [spin-cast](https://github.com/rubyspins/spin-cast) to reach other processes.

## 0.1.0

Needs Road 0.13, for broadcasts over 2000 bytes.

- Purpose-scoped stream signing (`SpinTurbo::Signer`, `SpinTurbo.sign_stream`, `SpinTurbo.verify_stream`) using `Road::Signed` with a separate derived key (`spin-turbo.stream.v1`).
- View helper `SpinTurbo.stream_from`, stream action builder `SpinTurbo.action`, and broadcasts (`append`, `prepend`, `before`, `after`, `replace`, `update`, `remove`, `refresh`).
- Form response helpers `SpinTurbo.turbo_stream?` and `SpinTurbo.stream_response`.
- Action Cable connection `SpinTurbo::Connection` with overridable `allow_stream?` and `SpinTurbo.cable` with same-origin checking by default (403 on cross-origin).
- Compiled-in `turbo.min.js` (Turbo 8.0.23, MIT) and same-origin CSRF hydration module served by `SpinTurbo::Assets` gzipped, with immutable versioned URLs and CSP-safe `SpinTurbo.script_tag`.
- `refresh_on_reconnect: true` on the script tag, and `request_id:` for refreshes.
