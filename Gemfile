# frozen_string_literal: true

source "https://rubygems.org"

# Specify runtime dependencies in the gemspec
gemspec

# Specify development dependencies below
gem "rubocop-minitest", ">= 0.39.0", require: false
gem "rubocop-rake", require: false
gem "rubocop-shopify", ">= 2.18", require: false if RUBY_VERSION >= "3.1"

gem "puma", ">= 5.0.0"
gem "rack-cors"
gem "rackup", ">= 2.1.0"

gem "activesupport"
# Fix io-console install error when Ruby 3.0.
gem "debug" if RUBY_VERSION >= "3.1"
# Avoid i18n 1.15.0, which breaks on Ruby 3.1 (ruby-i18n/i18n#735).
gem "i18n", "!= 1.15.0"
gem "rake", "~> 13.0"
# Avoid regexp_parser 2.13.2, which breaks json_schemer 2.5.0 at load (ammar/regexp_parser#116).
gem "regexp_parser", "!= 2.13.2"
# sorbet-static has no Windows build, and the tests load the runtime only.
gem Gem.win_platform? ? "sorbet-runtime" : "sorbet-static-and-runtime" if RUBY_VERSION >= "3.0"
gem "yard", "~> 0.9"
gem "yard-sorbet", "~> 0.9" if RUBY_VERSION >= "3.1"

group :test do
  gem "event_stream_parser", ">= 1.0"
  gem "faraday", ">= 2.0"
  gem "jwt"
  gem "minitest", "~> 5.1", require: false
  gem "mocha"
  gem "webmock"
end
