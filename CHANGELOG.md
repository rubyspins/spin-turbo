# Changelog

## 0.1.0

- Purpose-scoped stream signing (`SpinTurbo::Signer`, `SpinTurbo.sign_stream`, `SpinTurbo.verify_stream`) using `Road::Signed` with a separate derived key (`spin-turbo.stream.v1`).
- View helper `SpinTurbo.stream_from`, stream action builder `SpinTurbo.action`, and broadcasts (`append`, `prepend`, `before`, `after`, `replace`, `update`, `remove`, `refresh`).
- Form response helpers `SpinTurbo.turbo_stream?` and `SpinTurbo.stream_response`.
- Action Cable connection `SpinTurbo::Connection` with overridable `allow_stream?` and `SpinTurbo.cable` with same-origin checking by default (403 on cross-origin).
- Compiled-in `turbo.min.js` (Turbo 8.0.23, MIT) and same-origin CSRF hydration module served by `SpinTurbo::Assets` with immutable versioned URLs and CSP-safe `SpinTurbo.script_tag`.
