# frozen_string_literal: true

require_relative "lib/spin_turbo/version"

Gem::Specification.new do |spec|
  spec.name = "spin-turbo"
  spec.version = SpinTurbo::VERSION
  spec.authors = ["SpinTurbo contributors"]
  spec.summary = "Live page updates with Turbo Streams for Spin Road apps, on CRuby and Spinel"
  spec.description = "Purpose-scoped signed stream names, Turbo Stream broadcasts, form responses, " \
                     "origin-checked Action Cable connections, and compiled-in Turbo assets for Spin Road. " \
                     "Runs on CRuby and compiles natively with Spinel."
  spec.license = "MIT"
  spec.homepage = "https://github.com/rubyspins/spin-turbo"
  spec.metadata = {
    "changelog_uri" => "https://github.com/rubyspins/spin-turbo/blob/main/CHANGELOG.md",
    "source_code_uri" => "https://github.com/rubyspins/spin-turbo",
  }
  spec.required_ruby_version = ">= 3.3"

  spec.files = [
    "CHANGELOG.md",
    "LICENSE",
    "README.md",
    "spin.toml",
    "spin-turbo.rb",
    "spin_turbo.rb",
    *Dir.glob("lib/**/*.rb", base: __dir__).sort,
    *Dir.glob("sig/**/*.rbs", base: __dir__).sort,
    *Dir.glob("vendor/turbo/*", base: __dir__).sort,
  ].uniq
  spec.require_paths = ["lib"]
  # TODO before the first release: ">= 0.13.0", the first with Road::Broadcast::MAX. spin.toml too.
  spec.add_dependency "spin-road", ">= 0.12.4", "< 1"
  # rbs -I sig validate checks the signatures in sig/ (bin/verify runs it).
  spec.add_development_dependency "rbs", ">= 3.4", "< 5"
end
