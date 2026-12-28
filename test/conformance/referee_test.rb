# frozen_string_literal: true

require "test_helper"
require_relative "../../conformance/referee"

module Conformance
  class RefereeTest < ActiveSupport::TestCase
    test "the referee package is an exact version" do
      assert_equal "@modelcontextprotocol/conformance@0.2.0", REFEREE_PACKAGE
    end

    test "runs adds one run per older spec version to the default selection" do
      assert_equal(
        [
          { port: 3000, verbose: true },
          { port: 3000, verbose: true, spec_version: "2025-11-25" },
          { port: 3000, verbose: true, spec_version: "2025-06-18" },
          { port: 3000, verbose: true, spec_version: "2025-03-26" },
        ],
        Conformance.runs({ port: 3000, verbose: true }),
      )
    end

    test "runs makes the one run of an explicit spec version" do
      assert_equal [{ spec_version: "2025-11-25" }], Conformance.runs({ spec_version: "2025-11-25" })
    end

    test "runs makes the one run of a single scenario" do
      assert_equal [{ scenario: "ping", verbose: true }], Conformance.runs({ scenario: "ping", verbose: true })
    end

    test "runs makes the one run of a frozen requirement set" do
      assert_equal [{ requirements: "2026-07-28" }], Conformance.runs({ requirements: "2026-07-28" })
    end
  end
end
