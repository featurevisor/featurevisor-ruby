require_relative "lib/featurevisor/version"

Gem::Specification.new do |spec|
  spec.name          = "featurevisor-schemas"
  spec.version       = Featurevisor::VERSION
  spec.authors       = ["Fahad Heylaal"]
  spec.summary       = "Schemas for Featurevisor"
  spec.description   = "Validate data against the schemas a Featurevisor datafile carries"
  spec.homepage      = "https://featurevisor.com/docs/schemas/"
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 3.0.0"

  spec.metadata = {
    "source_code_uri" => "https://github.com/featurevisor/featurevisor-ruby",
    "documentation_uri" => "https://featurevisor.com/docs/sdks/ruby/#schemas",
    "bug_tracker_uri" => "https://github.com/featurevisor/featurevisor-ruby/issues",
    "allowed_push_host" => "https://rubygems.org",
    "rubygems_mfa_required" => "true"
  }

  spec.files = %w[lib/featurevisor-schemas.rb lib/featurevisor/schemas.rb] + Dir.glob("lib/featurevisor/schemas/*.rb") + %w[README.md RELEASE_NOTES.md LICENSE]
  spec.require_paths = ["lib"]

  spec.add_dependency "featurevisor", "= #{Featurevisor::VERSION}"
end
