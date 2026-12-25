# frozen_string_literal: true

require "test_helper"

module MCP
  class JsonElementsTest < ActiveSupport::TestCase
    test "counts array elements and object members at every depth" do
      # The members `a` and `b`, the two elements of `a`, and the member `c`.
      value = { a: [1, 2], b: { c: "x" } }

      refute JsonElements.exceed?(value, 5)
      assert JsonElements.exceed?(value, 4)
    end

    test "a scalar and an empty container have no elements" do
      [nil, 1, "text", [], {}].each do |value|
        refute JsonElements.exceed?(value, 0), value.inspect
      end
    end

    test "stops at the container that passes the limit" do
      unread = [1]
      unread.expects(:size).never

      assert JsonElements.exceed?([unread, 1, 1], 2)
    end
  end
end
