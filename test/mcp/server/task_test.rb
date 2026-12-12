# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    class TaskTest < ActiveSupport::TestCase
      def new_task
        Task.new(
          task_id: "task-1",
          request_method: Methods::TOOLS_CALL,
          ttl_ms: 60_000,
          poll_interval_ms: 5_000,
        )
      end

      test "initializes with working status" do
        task = new_task
        assert_equal Task::STATUS_WORKING, task.status
        refute task.terminal?
        refute task.cancelled?
        assert_nil task.result
        assert_kind_of Time, task.created_at
        assert_equal task.created_at, task.last_updated_at
      end

      test "transitions from working to input_required and back" do
        task = new_task
        task.transition_to(Task::STATUS_INPUT_REQUIRED, message: "need creds")
        assert_equal Task::STATUS_INPUT_REQUIRED, task.status
        assert_equal "need creds", task.status_message

        task.transition_to(Task::STATUS_WORKING)
        assert_equal Task::STATUS_WORKING, task.status
      end

      test "completed is terminal and stores result" do
        task = new_task
        payload = { content: [{ type: "text", text: "ok" }] }
        task.transition_to(Task::STATUS_COMPLETED, result: payload)
        assert task.terminal?
        assert_equal payload, task.result
      end

      test "rejects transitions from terminal statuses" do
        task = new_task
        task.transition_to(Task::STATUS_COMPLETED, result: {})
        assert_raises(Task::IllegalStateTransition) do
          task.transition_to(Task::STATUS_FAILED)
        end
      end

      test "rejects self-transition from working to working" do
        task = new_task
        assert_raises(Task::IllegalStateTransition) do
          task.transition_to(Task::STATUS_WORKING)
        end
      end

      test "rejects unknown status" do
        task = new_task
        assert_raises(Task::IllegalStateTransition) do
          task.transition_to("bogus")
        end
      end

      test "expired? respects ttl_ms" do
        task = Task.new(
          task_id: "t",
          request_method: Methods::TOOLS_CALL,
          ttl_ms: 10, # 10 ms
        )
        refute task.expired?
        sleep 0.05
        assert task.expired?
      end

      test "expired? returns false when ttl_ms is nil" do
        task = Task.new(task_id: "t", request_method: Methods::TOOLS_CALL, ttl_ms: nil)
        refute task.expired?
      end

      test "request_cancel! sets cooperative cancel flag without transitioning" do
        task = new_task
        task.request_cancel!
        assert task.cancelled?
        assert_equal Task::STATUS_WORKING, task.status
      end

      test "to_wire_hash includes required camelCase fields" do
        task = new_task
        task.transition_to(Task::STATUS_INPUT_REQUIRED, message: "input please")
        hash = task.to_wire_hash
        assert_equal "task-1", hash[:taskId]
        assert_equal Task::STATUS_INPUT_REQUIRED, hash[:status]
        assert_equal "input please", hash[:statusMessage]
        assert_equal 60_000, hash[:ttlMs]
        assert_equal 5_000, hash[:pollIntervalMs]
        assert_match(/\A\d{4}-\d{2}-\d{2}T/, hash[:createdAt])
        assert_match(/\A\d{4}-\d{2}-\d{2}T/, hash[:lastUpdatedAt])
      end

      test "to_wire_hash omits nil statusMessage and pollIntervalMs but keeps null ttlMs" do
        task = Task.new(
          task_id: "t",
          request_method: Methods::TOOLS_CALL,
          ttl_ms: nil,
        )
        hash = task.to_wire_hash
        refute hash.key?(:statusMessage)
        refute hash.key?(:pollIntervalMs)
        assert hash.key?(:ttlMs)
        assert_nil hash[:ttlMs]
      end

      test "to_detailed_hash inlines result on completed" do
        task = new_task
        payload = { content: [], isError: false }
        task.transition_to(Task::STATUS_COMPLETED, result: payload)
        hash = task.to_detailed_hash
        assert_equal Task::STATUS_COMPLETED, hash[:status]
        assert_equal payload, hash[:result]
        refute hash.key?(:error)
      end

      test "to_detailed_hash inlines error on failed" do
        task = new_task
        error = { code: -32603, message: "kaboom" }
        task.transition_to(Task::STATUS_FAILED, message: "kaboom", error: error)
        hash = task.to_detailed_hash
        assert_equal Task::STATUS_FAILED, hash[:status]
        assert_equal error, hash[:error]
        refute hash.key?(:result)
      end

      test "to_detailed_hash carries no status-specific member while working" do
        hash = new_task.to_detailed_hash
        refute hash.key?(:result)
        refute hash.key?(:error)
      end

      test "to_create_result_hash is flat with resultType task" do
        hash = new_task.to_create_result_hash
        assert_equal "task", hash[:resultType]
        assert_equal "task-1", hash[:taskId]
        assert_equal Task::STATUS_WORKING, hash[:status]
      end

      test "finish records a terminal status once" do
        task = new_task

        assert task.finish(Task::STATUS_COMPLETED, result: { content: [] })
        refute task.finish(Task::STATUS_FAILED, message: "late", error: { code: -32603, message: "late" })
        assert_equal Task::STATUS_COMPLETED, task.status
        assert_nil task.error
      end

      test "cancel! cancels a running task and leaves a finished one alone" do
        running = new_task
        assert running.cancel!("stop")
        assert_equal Task::STATUS_CANCELLED, running.status
        assert_equal "stop", running.status_message
        assert_predicate running, :cancelled?

        finished = new_task
        finished.finish(Task::STATUS_COMPLETED, result: {})
        refute finished.cancel!("stop")
        assert_equal Task::STATUS_COMPLETED, finished.status
        refute_predicate finished, :cancelled?
      end

      test "of a completion and a cancellation that race, exactly one is recorded" do
        50.times do
          task = new_task
          outcomes = [
            Thread.new { task.finish(Task::STATUS_COMPLETED, result: {}) },
            Thread.new { task.cancel!("stop") },
          ].map(&:value)

          assert_equal [false, true], outcomes.sort_by(&:to_s)
        end
      end

      test "update_status_message does not change a finished task" do
        task = new_task
        task.finish(Task::STATUS_FAILED, message: "Internal error", error: { code: -32603, message: "Internal error" })
        task.update_status_message("still working")

        assert_equal "Internal error", task.status_message
      end

      test "a task records its owner" do
        task = Task.new(task_id: "task-2", request_method: Methods::TOOLS_CALL, owner: ["https://as.example", "alice", "app"])

        assert_equal ["https://as.example", "alice", "app"], task.owner
        assert_nil new_task.owner
      end

      test "await_input! parks the task with the outstanding requests" do
        task = new_task
        requests = { "who" => { method: "elicitation/create", params: { message: "?" } } }
        task.await_input!(requests)

        assert_equal Task::STATUS_INPUT_REQUIRED, task.status
        assert_equal requests, task.to_detailed_hash[:inputRequests]
      end

      test "await_input! rejects keys reused over the task's lifetime" do
        task = new_task
        task.await_input!("who" => { method: "elicitation/create" })
        task.supply_input!("who" => { action: "accept" })

        assert_raises(Task::DuplicateInputRequestKey) do
          task.await_input!("who" => { method: "elicitation/create" })
        end
      end

      test "supply_input! ignores keys that are not outstanding" do
        task = new_task
        task.await_input!("who" => { method: "elicitation/create" })

        refute task.supply_input!("bogus" => { action: "accept" })
        assert_equal Task::STATUS_INPUT_REQUIRED, task.status
        assert_nil task.input_responses_snapshot
      end

      test "supply_input! keeps the task parked on a partial set and resumes on the full set" do
        task = new_task
        task.await_input!(
          "first" => { method: "elicitation/create" },
          "second" => { method: "elicitation/create" },
        )

        refute task.supply_input!("first" => { action: "accept" })
        assert_equal Task::STATUS_INPUT_REQUIRED, task.status
        assert_equal ["second"], task.to_detailed_hash[:inputRequests].keys

        assert task.supply_input!("second" => { action: "decline" })
        assert_equal Task::STATUS_WORKING, task.status
        assert_equal(
          { "first" => { action: "accept" }, "second" => { action: "decline" } },
          task.input_responses_snapshot,
        )
      end

      test "supply_input! is a no-op outside input_required" do
        task = new_task
        refute task.supply_input!("who" => { action: "accept" })
        assert_equal Task::STATUS_WORKING, task.status
      end

      test "wait_for_terminal blocks until terminal status is reached" do
        task = new_task

        waiter = Thread.new do
          task.wait_for_terminal
          :done
        end
        Thread.pass
        refute waiter.join(0.05)

        task.transition_to(Task::STATUS_COMPLETED, result: {})
        assert_equal :done, waiter.value
      end
    end
  end
end
