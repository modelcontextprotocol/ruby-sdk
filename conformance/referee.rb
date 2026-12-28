# frozen_string_literal: true

module Conformance
  # An exact version, not a dist-tag: a dist-tag moves, or stops moving, without notice (`alpha` kept pointing at
  # a prerelease after 0.2.0 was released), so the suite that runs would not be the one this repository was checked against.
  #
  # When this version changes, check which spec release a suite run without `--spec-version` targets
  # (`npx <package> server --help`) and add a release it no longer covers to `OLDER_SPEC_VERSIONS`:
  # the scenarios of a release that no run covers stop running, and nothing fails.
  REFEREE_PACKAGE = "@modelcontextprotocol/conformance@0.2.0"

  # A suite run without `--spec-version` targets the latest spec release only, which leaves out the scenarios that
  # exist only for older lifecycles (`server-initialize`, `ping`, `sse-retry` and others at 2025-11-25,
  # the client's `auth/2025-03-26-*` at 2025-03-26). 2025-06-18 selects no scenario that these do not; it is listed
  # so that what depends on the negotiated version is checked at that version too.
  # The suite has no scenario for 2024-11-05.
  OLDER_SPEC_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26"].freeze

  class << self
    # The runner options of each run `rake conformance:test` makes: the selection given, as given,
    # or else the default selection followed by one run per older spec version.
    def runs(options)
      return [options.dup] if options[:scenario] || options[:spec_version] || options[:requirements]

      [options.dup] + OLDER_SPEC_VERSIONS.map { |spec_version| options.merge(spec_version: spec_version) }
    end
  end
end
