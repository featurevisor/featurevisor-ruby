require_relative "lib/featurevisor/version"

Gem::Specification.new do |spec|
  spec.name          = "featurevisor"
  spec.version       = Featurevisor::VERSION
  spec.authors       = ["Fahad Heylaal"]
  spec.summary       = "Featurevisor Ruby SDK"
  spec.description   = "Featurevisor Ruby SDK with CLI tools for feature flags management"
  spec.homepage      = "https://featurevisor.com"
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 3.0.0"

  spec.metadata = {
    "source_code_uri" => "https://github.com/featurevisor/featurevisor-ruby",
    "documentation_uri" => "https://featurevisor.com/docs/sdks/ruby/",
    "bug_tracker_uri" => "https://github.com/featurevisor/featurevisor-ruby/issues",
    "allowed_push_host" => "https://rubygems.org",
    "rubygems_mfa_required" => "true"
  }

  spec.files         = (Dir.glob("lib/**/*") + Dir.glob("bin/**/*") + %w[README.md RELEASE_NOTES.md LICENSE]).reject do |file|
    file == "lib/featurevisor/openfeature_provider.rb" || file == "lib/featurevisor-openfeature.rb" ||
      file == "lib/featurevisor-schemas.rb" || file == "lib/featurevisor/schemas.rb" || file.start_with?("lib/featurevisor/schemas/")
  end
  spec.bindir        = "bin"
  spec.executables   = ["featurevisor"]
  spec.require_paths = ["lib"]

  spec.add_dependency "benchmark", ">= 0", "< 1"
  spec.add_development_dependency "rspec", "~> 3.12"
  spec.add_development_dependency "rake", "~> 13.0"
end
