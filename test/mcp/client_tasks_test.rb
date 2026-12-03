# frozen_string_literal: true

require "test_helper"

module MCP
  # Client-side driving of the SEP-2663 Tasks extension: `get_task`, `wait_task`, `cancel_task`,
  # and the transparent `call_tool(wait_for_task: true)` path.
  class ClientTasksTest < Minitest::Test
    TASK_ID = "786512e2-9e0d-44bd-8f29-789f320fe840"

    def test_get_task_sends_tasks_get_and_returns_the_result
      transport = mock
      transport.expects(:send_request).with do |args|
        request = args[:request]
        request[:method] == "tasks/get" && request[:params] == { taskId: TASK_ID }
      end.returns(response_with(task_result("working"))).once

      result = Client.new(transport: transport).get_task(task_id: TASK_ID)

      assert_equal("working", result["status"])
      assert_equal(TASK_ID, result["taskId"])
    end

    def test_get_task_raises_server_error_for_unknown_task
      transport = mock
      transport.expects(:send_request).returns({
        "jsonrpc" => "2.0",
        "id" => 1,
        "error" => { "code" => -32602, "message" => "Task not found: #{TASK_ID}" },
      }).once

      error = assert_raises(Client::ServerError) do
        Client.new(transport: transport).get_task(task_id: TASK_ID)
      end
      assert_equal(-32602, error.code)
    end

    def test_get_task_raises_validation_error_without_result
      transport = mock
      transport.expects(:send_request).returns({ "jsonrpc" => "2.0", "id" => 1 }).once

      assert_raises(Client::ValidationError) do
        Client.new(transport: transport).get_task(task_id: TASK_ID)
      end
    end

    def test_cancel_task_sends_tasks_cancel_and_returns_the_ack
      transport = mock
      transport.expects(:send_request).with do |args|
        request = args[:request]
        request[:method] == "tasks/cancel" && request[:params] == { taskId: TASK_ID }
      end.returns(response_with({ "resultType" => "complete" })).once

      ack = Client.new(transport: transport).cancel_task(task_id: TASK_ID)

      assert_equal({ "resultType" => "complete" }, ack)
    end

    def test_cancel_task_raises_validation_error_for_a_result_that_is_not_an_object
      transport = mock
      transport.expects(:send_request).returns({ "jsonrpc" => "2.0", "id" => 1, "result" => "done" }).once

      assert_raises(Client::ValidationError) do
        Client.new(transport: transport).cancel_task(task_id: TASK_ID)
      end
    end

    def test_wait_task_ends_the_wait_between_polls_when_cancelled
      transport = mock
      transport.expects(:send_notification).never
      transport.expects(:send_request).once.returns(response_with(task_result("working", "pollIntervalMs" => 30_000)))

      # The first hook belongs to the poll and the second to the wait that follows it,
      # so cancelling as the second one is registered cancels during the wait, whatever the timing.
      cancellation = MCP::Cancellation.new
      registrations = 0
      register = cancellation.method(:on_cancel)
      cancellation.define_singleton_method(:on_cancel) do |&block|
        register.call(&block).tap { cancel(reason: "enough") if (registrations += 1) == 2 }
      end

      error = assert_raises(MCP::CancelledError) do
        Client.new(transport: transport).wait_task(task_id: TASK_ID, cancellation: cancellation)
      end

      assert_equal("enough", error.reason)
    end

    def test_wait_task_polls_until_completed_honoring_poll_interval
      final_result = { "content" => [{ "type" => "text", "text" => "done" }], "isError" => false }
      transport = mock
      transport.expects(:send_request).twice.returns(
        response_with(task_result("working", "pollIntervalMs" => 10)),
        response_with(task_result("completed", "result" => final_result)),
      )

      task = Client.new(transport: transport).wait_task(task_id: TASK_ID)

      assert_equal("completed", task["status"])
      assert_equal(final_result, task["result"])
    end

    def test_wait_task_waits_at_least_the_minimum_interval_whatever_the_server_suggests
      transport = mock
      transport.expects(:send_request).twice.returns(
        response_with(task_result("working", "pollIntervalMs" => 0)),
        response_with(task_result("completed", "result" => {})),
      )
      client = Client.new(transport: transport)
      client.expects(:sleep).with(Client::MIN_TASK_POLL_INTERVAL_SECONDS).once

      client.wait_task(task_id: TASK_ID)
    end

    def test_wait_task_gives_up_after_its_timeout
      transport = mock
      transport.stubs(:send_request).returns(response_with(task_result("working", "pollIntervalMs" => 20)))

      error = assert_raises(Client::TaskTimeoutError) do
        Client.new(transport: transport).wait_task(task_id: TASK_ID, timeout: 0.25)
      end
      assert_equal("working", error.task["status"])
    end

    def test_wait_task_raises_task_failed_error_with_the_json_rpc_error
      transport = mock
      transport.expects(:send_request).returns(
        response_with(task_result("failed", "error" => { "code" => -32603, "message" => "kaboom" })),
      ).once

      error = assert_raises(Client::TaskFailedError) do
        Client.new(transport: transport).wait_task(task_id: TASK_ID)
      end
      assert_equal(-32603, error.error["code"])
      assert_match(/kaboom/, error.message)
    end

    def test_wait_task_raises_task_cancelled_error
      transport = mock
      transport.expects(:send_request).returns(response_with(task_result("cancelled"))).once

      assert_raises(Client::TaskCancelledError) do
        Client.new(transport: transport).wait_task(task_id: TASK_ID)
      end
    end

    def test_wait_task_raises_task_input_required_error_with_input_requests
      input_requests = { "req-1" => { "method" => "elicitation/create", "params" => {} } }
      transport = mock
      transport.expects(:send_request).returns(
        response_with(task_result("input_required", "inputRequests" => input_requests)),
      ).once

      error = assert_raises(Client::TaskInputRequiredError) do
        Client.new(transport: transport).wait_task(task_id: TASK_ID)
      end
      assert_equal(input_requests, error.input_requests)
    end

    def test_call_tool_returns_the_create_task_result_by_default
      transport = mock
      transport.expects(:send_request).returns(response_with(create_task_result)).once

      response = Client.new(transport: transport).call_tool(name: "slow_tool")

      assert_equal("task", response.dig("result", "resultType"))
      assert_equal(TASK_ID, response.dig("result", "taskId"))
    end

    def test_call_tool_with_wait_for_task_polls_to_the_final_result
      final_result = { "content" => [{ "type" => "text", "text" => "done" }], "isError" => false }
      transport = mock
      transport.expects(:send_request).times(3).returns(
        response_with(create_task_result),
        response_with(task_result("working", "pollIntervalMs" => 10)),
        response_with(task_result("completed", "result" => final_result)),
      )

      response = Client.new(transport: transport).call_tool(name: "slow_tool", wait_for_task: true)

      assert_equal(final_result, response["result"])
    end

    def test_call_tool_with_wait_for_task_passes_synchronous_results_through
      sync_result = { "content" => [{ "type" => "text", "text" => "fast" }], "isError" => false }
      transport = mock
      transport.expects(:send_request).returns(response_with(sync_result)).once

      response = Client.new(transport: transport).call_tool(name: "fast_tool", wait_for_task: true)

      assert_equal(sync_result, response["result"])
    end

    private

    def response_with(result)
      { "jsonrpc" => "2.0", "id" => 1, "result" => result }
    end

    def task_result(status, extra = {})
      {
        "resultType" => "complete",
        "taskId" => TASK_ID,
        "status" => status,
        "createdAt" => "2026-07-03T00:00:00Z",
        "lastUpdatedAt" => "2026-07-03T00:00:00Z",
        "ttlMs" => 60_000,
      }.merge(extra)
    end

    def create_task_result
      task_result("working").merge("resultType" => "task", "pollIntervalMs" => 10)
    end
  end
end
