# frozen_string_literal: true

require "test_helper"

module MCP
  class AnnotationsTest < ActiveSupport::TestCase
    def test_initialization
      annotations = Annotations.new(audience: ["user"], priority: 0.8)

      assert_equal(["user"], annotations.audience)
      assert_equal(0.8, annotations.priority)
      assert_nil(annotations.last_modified)

      assert_equal({ audience: ["user"], priority: 0.8 }, annotations.to_h)
    end

    def test_initialization_with_all_attributes
      timestamp = Time.utc(2025, 1, 12, 15, 0, 58).iso8601
      annotations = Annotations.new(audience: ["user"], priority: 0.8, last_modified: timestamp)

      assert_equal(["user"], annotations.audience)
      assert_equal(0.8, annotations.priority)
      assert_equal(timestamp, annotations.last_modified)

      assert_equal({ audience: ["user"], priority: 0.8, lastModified: timestamp }, annotations.to_h)
    end

    def test_initialization_by_default
      annotations = Annotations.new

      assert_nil(annotations.audience)
      assert_nil(annotations.priority)
      assert_nil(annotations.last_modified)

      assert_equal({}, annotations.to_h)
    end

    def test_initialization_with_partial_attributes
      annotations = Annotations.new(audience: ["user"])

      assert_equal(["user"], annotations.audience)
      assert_nil(annotations.priority)
      assert_nil(annotations.last_modified)

      assert_equal({ audience: ["user"] }, annotations.to_h)
    end

    def test_initialization_with_last_modified_only
      timestamp = Time.utc(2025, 1, 12, 15, 0, 58).iso8601
      annotations = Annotations.new(last_modified: timestamp)

      assert_nil(annotations.audience)
      assert_nil(annotations.priority)
      assert_equal(timestamp, annotations.last_modified)

      assert_equal({ lastModified: timestamp }, annotations.to_h)
    end

    def test_valid_priority_at_lower_bound
      assert_nothing_raised do
        Annotations.new(priority: 0)
      end
    end

    def test_valid_priority_at_upper_bound
      assert_nothing_raised do
        Annotations.new(priority: 1)
      end
    end

    def test_invalid_priority_above_upper_bound
      exception = assert_raises(ArgumentError) do
        Annotations.new(priority: 1.5)
      end
      assert_equal("The value of priority must be between 0 and 1.", exception.message)
    end

    def test_invalid_priority_below_lower_bound
      exception = assert_raises(ArgumentError) do
        Annotations.new(priority: -0.1)
      end
      assert_equal("The value of priority must be between 0 and 1.", exception.message)
    end

    def test_valid_audience_with_user
      assert_nothing_raised do
        Annotations.new(audience: ["user"])
      end
    end

    def test_valid_audience_with_assistant
      assert_nothing_raised do
        Annotations.new(audience: ["assistant"])
      end
    end

    def test_valid_audience_with_multiple_roles
      assert_nothing_raised do
        Annotations.new(audience: ["user", "assistant"])
      end
    end

    def test_valid_audience_with_empty_array
      assert_nothing_raised do
        Annotations.new(audience: [])
      end
    end

    def test_invalid_audience_with_unknown_role
      exception = assert_raises(ArgumentError) do
        Annotations.new(audience: ["developers"])
      end
      assert_equal('The value of audience must be an array of "user" or "assistant".', exception.message)
    end

    def test_invalid_audience_with_mixed_roles
      exception = assert_raises(ArgumentError) do
        Annotations.new(audience: ["user", "developers"])
      end
      assert_equal('The value of audience must be an array of "user" or "assistant".', exception.message)
    end

    def test_invalid_audience_when_not_array
      exception = assert_raises(ArgumentError) do
        Annotations.new(audience: "user")
      end
      assert_equal('The value of audience must be an array of "user" or "assistant".', exception.message)
    end

    def test_from_keeps_an_annotations_instance
      annotations = Annotations.new(audience: ["user"])

      assert_same(annotations, Annotations.from(annotations))
      assert_nil(Annotations.from(nil))
    end

    def test_from_builds_annotations_from_a_hash_in_either_spelling
      expected = { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" }

      [
        { audience: ["user"], priority: 0.5, last_modified: "2025-01-12T15:00:58Z" },
        { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" },
        { "audience" => ["user"], "priority" => 0.5, "lastModified" => "2025-01-12T15:00:58Z" },
      ].each do |hash|
        assert_equal(expected, Annotations.from(hash).to_h)
      end
    end

    def test_from_validates_a_hash_as_new_does
      assert_raises(ArgumentError) { Annotations.from({ priority: 2 }) }
      assert_raises(ArgumentError) { Annotations.from({ unknown: true }) }
    end

    def test_a_priority_that_is_not_a_number_is_refused
      [true, false, "0.5", [0.5], Complex(0, 1), Rational(1, 2), Float::NAN, Float::INFINITY, BasicObject.new].each do |priority|
        exception = assert_raises(ArgumentError) { Annotations.new(priority: priority) }

        assert_equal("The value of priority must be between 0 and 1.", exception.message)
        assert_raises(ArgumentError) { Annotations.from({ priority: priority }) }
      end
    end

    def test_from_treats_an_attribute_given_as_nil_as_absent
      assert_equal({ audience: ["user"] }, Annotations.from({ audience: ["user"], priority: nil, lastModified: nil }).to_h)
    end

    def test_from_does_not_change_the_hash_it_is_given
      hash = { "audience" => ["user"], lastModified: "2025-01-12T15:00:58Z" }.freeze

      Annotations.from(hash)

      assert_equal({ "audience" => ["user"], lastModified: "2025-01-12T15:00:58Z" }, hash)
    end

    def test_from_refuses_an_attribute_given_more_than_once
      [
        { last_modified: "2025-01-12T15:00:58Z", lastModified: "2026-01-12T15:00:58Z" },
        { priority: 0.1, "priority" => 0.9 },
      ].each do |hash|
        error = assert_raises(ArgumentError) { Annotations.from(hash) }

        assert_match(/more than once/, error.message)
      end
    end

    def test_from_refuses_what_is_neither_annotations_nor_a_hash
      error = assert_raises(ArgumentError) { Annotations.from([[:priority, 0.5]]) }
      assert_equal("annotations must be an MCP::Annotations or a Hash (got Array).", error.message)

      error = assert_raises(ArgumentError) { Annotations.from({ 1 => "x" }) }
      assert_equal("An annotations key must be a Symbol or a String (got 1).", error.message)
    end
  end
end
