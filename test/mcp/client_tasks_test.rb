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

    def test_wait_task_waits_at_most_the_maximum_interval_whatever_the_server_suggests
      [JSON.parse("1e400"), 10**400, 1e22, 1e25, 86_400_001].each do |poll_interval|
        transport = mock
        transport.expects(:send_request).twice.returns(
          response_with(task_result("working", "pollIntervalMs" => poll_interval)),
          response_with(task_result("completed", "result" => {})),
        )
        client = Client.new(transport: transport)
        client.expects(:sleep).with(86_400.0).once

        client.wait_task(task_id: TASK_ID)
      end
    end

    def test_wait_task_waits_the_minimum_interval_for_a_negative_infinite_suggestion
      transport = mock
      transport.expects(:send_request).twice.returns(
        response_with(task_result("working", "pollIntervalMs" => -JSON.parse("1e400"))),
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

    def test_wait_task_raises_task_failed_error_when_the_error_of_the_task_is_not_an_object
      ["kaboom", 5, 1.5, true, false, [1], []].each do |task_error|
        transport = mock
        transport.expects(:send_request).returns(response_with(task_result("failed", "error" => task_error))).once

        error = assert_raises(Client::TaskFailedError) do
          Client.new(transport: transport).wait_task(task_id: TASK_ID)
        end
        assert_equal("Task #{TASK_ID} failed: ", error.message)
        assert_equal(task_error, error.error)
      end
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

    def test_update_task_sends_tasks_update_and_returns_the_ack
      input_responses = { "req-1" => { "action" => "accept" } }
      transport = mock
      transport.expects(:send_request).with do |args|
        request = args[:request]
        request[:method] == "tasks/update" &&
          request[:params] == { taskId: TASK_ID, inputResponses: input_responses }
      end.returns(response_with({ "resultType" => "complete" })).once

      ack = Client.new(transport: transport).update_task(task_id: TASK_ID, input_responses: input_responses)

      assert_equal({ "resultType" => "complete" }, ack)
    end

    def test_update_task_raises_validation_error_for_a_result_that_is_not_an_object
      transport = mock
      transport.expects(:send_request).returns({ "jsonrpc" => "2.0", "id" => 1, "result" => [] }).once

      assert_raises(Client::ValidationError) do
        Client.new(transport: transport).update_task(task_id: TASK_ID, input_responses: {})
      end
    end

    def test_wait_task_asks_no_further_handler_once_cancelled
      input_requests = {
        "first" => { "method" => "elicitation/create", "params" => {} },
        "second" => { "method" => "sampling/createMessage", "params" => {} },
      }
      transport = mock
      transport.expects(:send_notification).never
      transport.expects(:send_request).once.returns(response_with(task_result("input_required", "inputRequests" => input_requests)))
      cancellation = MCP::Cancellation.new
      client = Client.new(transport: transport)
      client.on_elicitation do
        cancellation.cancel(reason: "enough")
        { "action" => "decline" }
      end
      client.on_sampling { flunk("No handler should run after the cancellation") }

      error = assert_raises(MCP::CancelledError) { client.wait_task(task_id: TASK_ID, cancellation: cancellation) }

      assert_equal("enough", error.reason)
    end

    def test_wait_task_drives_input_required_through_the_configured_handler
      input_requests = { "who" => { "method" => "elicitation/create", "params" => { "message" => "?" } } }
      answer = { "action" => "accept", "content" => { "name" => "Koichi" } }
      final_result = { "content" => [{ "type" => "text", "text" => "Hello, Koichi!" }] }

      transport = mock
      requests = []
      transport.stubs(:send_request).with do |args|
        requests << args[:request]
        true
      end.returns(
        response_with(task_result("input_required", "inputRequests" => input_requests)),
        response_with({ "resultType" => "complete" }),
        response_with(task_result("completed", "result" => final_result)),
      )

      elicited = []
      client = Client.new(transport: transport)
      client.on_elicitation do |params|
        elicited << params
        answer
      end
      task = client.wait_task(task_id: TASK_ID)

      assert_equal(final_result, task["result"])
      assert_equal([{ "message" => "?" }], elicited)
      update = requests.find { |request| request[:method] == "tasks/update" }
      assert_equal({ taskId: TASK_ID, inputResponses: { "who" => answer } }, update[:params])
    end

    def test_wait_task_does_not_answer_the_same_key_twice
      input_requests = { "who" => { "method" => "elicitation/create", "params" => {} } }

      transport = mock
      update_count = 0
      transport.stubs(:send_request).with do |args|
        update_count += 1 if args[:request][:method] == "tasks/update"
        true
      end.returns(
        response_with(task_result("input_required", "inputRequests" => input_requests, "pollIntervalMs" => 1)),
        response_with({ "resultType" => "complete" }),
        # The eventually-consistent server still reports input_required with
        # the same key; the client must keep polling instead of re-answering.
        response_with(task_result("input_required", "inputRequests" => input_requests, "pollIntervalMs" => 1)),
        response_with(task_result("completed", "result" => {})),
      )

      client = Client.new(transport: transport)
      client.on_elicitation { |_params| { "action" => "accept" } }
      task = client.wait_task(task_id: TASK_ID)

      assert_equal("completed", task["status"])
      assert_equal(1, update_count)
    end

    def test_wait_task_stops_answering_a_task_that_asks_under_a_new_key_at_every_poll
      polls = 0
      updates = 0
      test = self
      transport = Object.new
      transport.define_singleton_method(:send_request) do |request:, **|
        if request[:method] == "tasks/update"
          updates += 1
          test.send(:response_with, { "resultType" => "complete" })
        else
          polls += 1
          # Without a cap the wait would never end, so the transport ends it past the poll the cap allows.
          raise "The task was polled after the cap on rounds" if polls > 4

          input_requests = { "key-#{polls}" => { "method" => "roots/list", "params" => {} } }
          test.send(:response_with, test.send(:task_result, "input_required", "inputRequests" => input_requests))
        end
      end

      asked = 0
      client = Client.new(transport: transport, input_required_max_rounds: 3)
      client.on_roots do
        asked += 1
        { "roots" => [] }
      end

      error = assert_raises(Client::TaskInputRequiredError) { client.wait_task(task_id: TASK_ID) }

      assert_match(/after 3 rounds/, error.message)
      assert_equal({ "key-4" => { "method" => "roots/list", "params" => {} } }, error.input_requests)
      assert_equal(3, asked)
      assert_equal(3, updates)
    end

    def test_wait_task_returns_a_task_that_ends_after_the_last_round_the_cap_allows
      ask = ->(key) { { key => { "method" => "roots/list", "params" => {} } } }
      transport = mock
      transport.stubs(:send_request).returns(
        response_with(task_result("input_required", "inputRequests" => ask.call("first"))),
        response_with({ "resultType" => "complete" }),
        response_with(task_result("working", "pollIntervalMs" => 1)),
        # The key answered before is still listed, which is not another round.
        response_with(task_result("input_required", "inputRequests" => ask.call("first").merge(ask.call("second")))),
        response_with({ "resultType" => "complete" }),
        response_with(task_result("completed", "result" => {})),
      )

      asked = 0
      client = Client.new(transport: transport, input_required_max_rounds: 2)
      client.on_roots do
        asked += 1
        { "roots" => [] }
      end

      task = client.wait_task(task_id: TASK_ID)

      assert_equal("completed", task["status"])
      assert_equal(2, asked)
    end

    def test_wait_task_asks_no_handler_when_the_cap_on_rounds_is_zero
      input_requests = { "who" => { "method" => "elicitation/create", "params" => {} } }
      transport = mock
      transport.expects(:send_request).returns(
        response_with(task_result("input_required", "inputRequests" => input_requests)),
      ).once

      client = Client.new(transport: transport, input_required_max_rounds: 0)
      client.on_elicitation { flunk("No handler should run with a cap of zero") }

      error = assert_raises(Client::TaskInputRequiredError) { client.wait_task(task_id: TASK_ID) }

      assert_equal(input_requests, error.input_requests)
    end

    def test_wait_task_raises_for_kinds_without_a_handler
      input_requests = { "s1" => { "method" => "sampling/createMessage", "params" => {} } }
      transport = mock
      transport.expects(:send_request).returns(
        response_with(task_result("input_required", "inputRequests" => input_requests)),
      ).once

      client = Client.new(transport: transport)
      client.on_elicitation { |_params| {} }
      error = assert_raises(Client::TaskInputRequiredError) do
        client.wait_task(task_id: TASK_ID)
      end
      assert_match(%r{sampling/createMessage}, error.message)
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
