# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    class TaskRegistry
      class InMemoryTest < ActiveSupport::TestCase
        def build_task(id:, ttl_ms: 60_000)
          Task.new(
            task_id: id,
            request_method: Methods::TOOLS_CALL,
            ttl_ms: ttl_ms,
          )
        end

        setup do
          @store = InMemory.new
        end

        test "save and find returns the same task" do
          task = build_task(id: "a")
          @store.save(task)
          assert_same task, @store.find("a")
        end

        test "find returns nil for unknown id" do
          assert_nil @store.find("missing")
        end

        test "find does not return an expired task and leaves it for delete_expired" do
          task = build_task(id: "short", ttl_ms: 5)
          @store.save(task)
          sleep 0.05

          assert_nil @store.find("short")
          assert_equal [task], @store.delete_expired
        end

        test "find keeps tasks with null ttl_ms forever" do
          task = build_task(id: "unlimited", ttl_ms: nil)
          @store.save(task)
          assert_same task, @store.find("unlimited")
        end

        test "delete_expired removes expired tasks nobody looked up and returns them" do
          expired = build_task(id: "short", ttl_ms: 5)
          @store.save(expired)
          @store.save(build_task(id: "long"))
          sleep 0.05

          assert_equal [expired], @store.delete_expired
          assert_equal 1, @store.size
          assert_empty @store.delete_expired
        end

        test "size counts the tasks held" do
          assert_equal 0, @store.size
          @store.save(build_task(id: "a"))
          @store.save(build_task(id: "b"))

          assert_equal 2, @store.size
        end

        test "delete removes the task" do
          @store.save(build_task(id: "x"))
          @store.delete("x")
          assert_nil @store.find("x")
        end
      end
    end
  end
end
