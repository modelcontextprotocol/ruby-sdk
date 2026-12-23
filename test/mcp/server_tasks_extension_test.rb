# frozen_string_literal: true

require "test_helper"

module MCP
  # Integration tests for the SEP-2663 Tasks extension over `Server#handle`.
  class ServerTasksExtensionTest < ActiveSupport::TestCase
    TASKS_CAPABILITY = { extensions: { Tasks::EXTENSION_ID => {} } }.freeze
    # Tasks plus form elicitation, required when a task embeds `elicitation/create`
    # requests (SEP-2575 forbids embedding requests for undeclared capabilities).
    ELICITING_CAPABILITIES = TASKS_CAPABILITY.merge(elicitation: { form: {} }).freeze

    setup do
      @echo_tool = Tool.define(
        name: "echo",
        input_schema: { properties: { text: { type: "string" } }, required: ["text"] },
      ) do |text:, server_context: nil|
        server_context&.task&.update_status_message("echoing")
        Tool::Response.new([{ type: "text", text: text }])
      end

      @server = build_server(tools: [@echo_tool])
    end

    test "a task-augmented tools/call returns a CreateTaskResult" do
      response = @server.handle(tool_call(text: "hi"))
      result = response[:result]

      assert_equal "task", result[:resultType]
      assert_kind_of String, result[:taskId]
      assert_match(/\A\d{4}-\d{2}-\d{2}T/, result[:createdAt])
      assert_match(/\A\d{4}-\d{2}-\d{2}T/, result[:lastUpdatedAt])
      assert result.key?(:ttlMs)
      assert_kind_of Integer, result[:pollIntervalMs]
    end

    test "tasks/get inlines the final tool result on completed" do
      task_id = @server.handle(tool_call(text: "hello")).dig(:result, :taskId)

      response = @server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))
      result = response[:result]

      assert_equal "complete", result[:resultType]
      assert_equal "completed", result[:status]
      assert_equal "echoing", result[:statusMessage]
      assert_equal "hello", result.dig(:result, :content, 0, :text)
      refute result.key?(:error)
    end

    test "a raising tool surfaces as failed with the JSON-RPC error inlined" do
      boom = Tool.define(name: "boom") { |**| raise "kaboom" }
      server = build_server(tools: [boom])

      task_id = server.handle(tool_call(name: "boom", arguments: {})).dig(:result, :taskId)
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]

      assert_equal "failed", result[:status]
      # As for a synchronous `tools/call`, the exception's own message does not reach the client.
      assert_equal({ code: -32603, message: "Internal error", data: "Internal error calling tool boom" }, result[:error])
      assert_equal "Internal error calling tool boom", result[:statusMessage]
      refute result.key?(:result)
    end

    test "the error of a failed task is the JSON-RPC error the same call answers synchronously" do
      tools = [
        Tool.define(name: "boom") { |**| raise "kaboom" },
        Tool.define(name: "refusing") do |**|
          raise Server::RequestHandlerError.new("Quota exceeded", nil, error_type: :invalid_params, error_data: { limit: 1 })
        end,
        Tool.define(name: "plain") { |**| raise Server::RequestHandlerError.new("Not now", nil, error_type: :invalid_request) },
        Tool.define(name: "coded") do |**|
          raise Server::RequestHandlerError.new("Too busy", nil, error_type: :internal_error, error_code: -32001)
        end,
        Tool.define(name: "false_data") do |**|
          raise Server::RequestHandlerError.new("Refused", nil, error_type: :invalid_params, error_data: false)
        end,
      ]
      as_tasks = build_server(tools: tools)
      synchronous = build_server(tools: tools, augmentation: ->(_request) { false })

      tools.map(&:name_value).each do |name|
        task_id = as_tasks.handle(tool_call(name: name, arguments: {})).dig(:result, :taskId)
        task_error = as_tasks.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :error)

        assert_equal synchronous.handle(tool_call(name: name, arguments: {}))[:error], task_error, "tool: #{name}"
      end
    end

    test "an error a tool raises for the client keeps its code, message and data in the failed task" do
      refusing = Tool.define(name: "refusing") do |**|
        raise Server::RequestHandlerError.new("Quota exceeded", nil, error_type: :invalid_params, error_data: { limit: 1 })
      end
      server = build_server(tools: [refusing])

      task_id = server.handle(tool_call(name: "refusing", arguments: {})).dig(:result, :taskId)
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]

      assert_equal({ code: -32602, message: "Invalid params", data: { limit: 1 } }, result[:error])
      assert_equal "Quota exceeded", result[:statusMessage]
    end

    test "a task is served to the principal that created it only" do
      alice = access_token(subject: "alice")
      bob = access_token(subject: "bob")
      server = build_server(tools: [@echo_tool], executor: GatedExecutor.new)
      task_id = server.handle(tool_call(text: "private"), auth_info: alice).dig(:result, :taskId)
      unknown = server.handle(tasks_request(Methods::TASKS_GET, task_id: "no-such-task"), auth_info: bob)[:error]

      [bob, access_token(subject: "alice", client_id: "other-app"), access_token(subject: "alice", issuer: "https://other.example"), nil].each do |other|
        [Methods::TASKS_GET, Methods::TASKS_CANCEL].each do |method|
          error = server.handle(tasks_request(method, task_id: task_id), auth_info: other)[:error]

          assert_equal(-32602, error[:code])
          # Indistinguishable from an id that does not exist.
          assert_equal unknown[:message].sub("no-such-task", task_id), error[:message]
        end
      end

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: alice)[:result]
      assert_equal "working", result[:status]
    end

    test "a token that names neither a subject nor a client gets no task" do
      anonymous_token = Server::OAuth::AccessToken.new(token: "opaque", scopes: ["mcp"])
      other_anonymous_token = Server::OAuth::AccessToken.new(token: "another", scopes: ["mcp"])
      server = build_server(tools: [@echo_tool], executor: GatedExecutor.new)

      result = server.handle(tool_call(text: "sync"), auth_info: anonymous_token)[:result]
      assert_equal "complete", result[:resultType]
      assert_equal "sync", result.dig(:content, 0, :text)

      required = build_server(tools: [@echo_tool], augmentation: ->(_request) { :required })
      error = required.handle(tool_call(text: "refused"), auth_info: anonymous_token)[:error]
      assert_equal(-32603, error[:code])
      assert_equal "A task needs a token that names a subject or a client", error[:message]

      # Nor does such a token find a task: not one created without a token, and not one "of" another such token.
      task_id = server.handle(tool_call(text: "hi")).dig(:result, :taskId)
      [anonymous_token, other_anonymous_token].each do |token|
        error = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: token)[:error]
        assert_equal "Task not found: #{task_id}", error[:message]
      end
    end

    test "a task whose work starts after the creator's token expired fails" do
      ran = false
      tool = Tool.define(name: "late") do |**|
        ran = true
        Tool::Response.new([{ type: "text", text: "done" }])
      end
      token = access_token(subject: "alice")
      executor = GatedExecutor.new
      server = build_server(tools: [tool], executor: executor)
      task_id = server.handle(tool_call(name: "late", arguments: {}), auth_info: token).dig(:result, :taskId)

      token.stubs(:expired?).returns(true)
      executor.run!

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: token)[:result]
      assert_equal "failed", result[:status]
      assert_equal "The authorization the task was created with has expired", result.dig(:error, :data)
      refute ran
    end

    test "a token whose subject and client are blank gets no task either" do
      blank = Server::OAuth::AccessToken.new(token: "opaque", subject: "", client_id: "")
      server = build_server(tools: [@echo_tool], executor: GatedExecutor.new)

      result = server.handle(tool_call(text: "sync"), auth_info: blank)[:result]

      assert_equal "complete", result[:resultType]
    end

    test "a task method that finds no task is not reported as an exception" do
      reported = []
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(exception, _context) { reported << exception }
      server = Server.new(
        name: "tasks_test_server",
        tools: [@echo_tool],
        configuration: configuration,
        task_augmentation: ->(_request) { true },
        task_executor: Server::TaskExecutor::Synchronous.new,
      )

      [Methods::TASKS_GET, Methods::TASKS_CANCEL].each do |method|
        error = server.handle(tasks_request(method, task_id: "no-such-task"))[:error]

        assert_equal(-32602, error[:code])
      end
      assert_empty reported

      # Any other invalid request to a task method still is.
      server.handle(tasks_request(Methods::TASKS_GET, task_id: 7))
      assert_equal 1, reported.size
    end

    test "a tool that runs as a task sees the authorization of the request that created it" do
      seen = nil
      tool = Tool.define(name: "whoami") do |server_context:|
        seen = server_context.auth_info
        Tool::Response.new([{ type: "text", text: "ok" }])
      end
      alice = access_token(subject: "alice")

      build_server(tools: [tool]).handle(tool_call(name: "whoami", arguments: {}), auth_info: alice)

      assert_same alice, seen
    end

    test "a request that does not require a task runs synchronously while the store is full" do
      server = Server.new(
        name: "tasks_test_server",
        tools: [@echo_tool],
        task_augmentation: ->(_request) { true },
        task_executor: Server::TaskExecutor::Synchronous.new,
        max_tasks: 1,
      )
      assert_equal "task", server.handle(tool_call(text: "first")).dig(:result, :resultType)

      result = server.handle(tool_call(text: "second"))[:result]

      assert_equal "complete", result[:resultType]
      assert_equal "second", result.dig(:content, 0, :text)
    end

    test "a request that requires a task is refused while the store is full" do
      server = Server.new(
        name: "tasks_test_server",
        tools: [@echo_tool],
        task_augmentation: ->(_request) { :required },
        task_executor: Server::TaskExecutor::Synchronous.new,
        max_tasks: 1,
      )
      server.handle(tool_call(text: "first"))

      error = server.handle(tool_call(text: "second"))[:error]

      assert_equal(-32603, error[:code])
      assert_equal "The server cannot accept another task at the moment", error[:message]
    end

    test "task_ttl_ms and task_poll_interval_ms set what a task advertises" do
      server = Server.new(
        name: "tasks_test_server",
        tools: [@echo_tool],
        task_augmentation: ->(_request) { true },
        task_executor: Server::TaskExecutor::Synchronous.new,
        task_ttl_ms: 60_000,
        task_poll_interval_ms: 250,
      )

      result = server.handle(tool_call(text: "hi"))[:result]

      assert_equal 60_000, result[:ttlMs]
      assert_equal 250, result[:pollIntervalMs]
    end

    test "capabilities assigned later still declare the extension" do
      @server.capabilities = { tools: { listChanged: true } }

      assert_equal({}, @server.capabilities.dig(:extensions, Tasks::EXTENSION_ID))
      assert_equal({ listChanged: true }, @server.capabilities[:tools])
    end

    test "a tool result with isError true completes the task" do
      failing = Tool.define(name: "reports_error") do |**|
        Tool::Response.new([{ type: "text", text: "bad" }], error: true)
      end
      server = build_server(tools: [failing])

      task_id = server.handle(tool_call(name: "reports_error", arguments: {})).dig(:result, :taskId)
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]

      assert_equal "completed", result[:status]
      assert result.dig(:result, :isError)
    end

    test "the CreateTaskResult is durably readable before it returns" do
      server = build_server(tools: [@echo_tool], executor: gated_executor = GatedExecutor.new)

      task_id = server.handle(tool_call(text: "later")).dig(:result, :taskId)
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]

      assert_equal "working", result[:status]
      refute result.key?(:result)

      gated_executor.run!
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "completed", result[:status]
    end

    test "tasks/cancel acknowledges with an empty result and cancels cooperatively" do
      server = build_server(tools: [@echo_tool], executor: gated_executor = GatedExecutor.new)
      task_id = server.handle(tool_call(text: "never")).dig(:result, :taskId)

      response = server.handle(tasks_request(Methods::TASKS_CANCEL, task_id: task_id))
      assert_equal({ resultType: "complete" }, response[:result])

      gated_executor.run!
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "cancelled", result[:status]
    end

    test "tasks/cancel on an already-terminal task still acknowledges" do
      task_id = @server.handle(tool_call(text: "done")).dig(:result, :taskId)

      response = @server.handle(tasks_request(Methods::TASKS_CANCEL, task_id: task_id))
      assert_equal({ resultType: "complete" }, response[:result])

      result = @server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "completed", result[:status]
    end

    test "an unknown taskId answers -32602" do
      response = @server.handle(tasks_request(Methods::TASKS_GET, task_id: "missing"))
      assert_equal(-32602, response.dig(:error, :code))
      assert_match(/Task not found/, response.dig(:error, :message))
    end

    test "a non-string taskId answers -32602" do
      response = @server.handle(tasks_request(Methods::TASKS_GET, task_id: 42))
      assert_equal(-32602, response.dig(:error, :code))
    end

    test "a legacy request to a tasks method answers -32601" do
      response = @server.handle(
        { jsonrpc: "2.0", id: 1, method: Methods::TASKS_GET, params: { taskId: "x" } },
      )
      assert_equal(-32601, response.dig(:error, :code))
    end

    test "a modern request without the extension declared answers -32021" do
      response = @server.handle(
        modern_request(Methods::TASKS_GET, { taskId: "x" }, capabilities: {}),
      )
      assert_equal(-32021, response.dig(:error, :code))
      assert_equal(
        { extensions: { Tasks::EXTENSION_ID => {} } },
        response.dig(:error, :data, :requiredCapabilities),
      )
    end

    test "tools/call from a non-declaring client runs synchronously" do
      response = @server.handle(
        modern_request(Methods::TOOLS_CALL, { name: "echo", arguments: { text: "sync" } }, capabilities: {}),
      )
      assert_equal "sync", response.dig(:result, :content, 0, :text)
      # A synchronous modern result is the standard shape, not a task handle.
      assert_equal "complete", response.dig(:result, :resultType)
    end

    test "a legacy tools/call runs synchronously even when augmentation elects the request" do
      response = @server.handle(
        { jsonrpc: "2.0", id: 1, method: Methods::TOOLS_CALL, params: { name: "echo", arguments: { text: "legacy" } } },
      )
      assert_equal "legacy", response.dig(:result, :content, 0, :text)
    end

    test "a required election against a non-declaring client answers -32021" do
      server = build_server(tools: [@echo_tool], augmentation: ->(_request) { :required })

      response = server.handle(
        modern_request(Methods::TOOLS_CALL, { name: "echo", arguments: { text: "x" } }, capabilities: {}),
      )
      assert_equal(-32021, response.dig(:error, :code))
    end

    test "the augmentation predicate elects per request" do
      server = build_server(
        tools: [@echo_tool],
        augmentation: ->(request) { request.dig(:arguments, :text) == "async" },
      )

      async_response = server.handle(tool_call(text: "async", server: server))
      sync_response = server.handle(tool_call(text: "sync", server: server))

      assert_equal "task", async_response.dig(:result, :resultType)
      assert_equal "sync", sync_response.dig(:result, :content, 0, :text)
    end

    test "requests failing validation keep failing synchronously" do
      response = @server.handle(tool_call(name: "echo", arguments: {}))
      assert response.dig(:result, :isError)
      assert_match(/Missing required arguments/, response.dig(:result, :content, 0, :text))

      server = Server.new(
        name: "tasks_test_server",
        tools: [@echo_tool],
        task_augmentation: ->(_request) { true },
        configuration: Configuration.new(max_tool_call_argument_elements: 1),
      )
      response = server.handle(tool_call(arguments: { text: "hi", more: "x" }))
      assert response.dig(:result, :isError)
      assert_match(/more than the maximum of 1 elements/, response.dig(:result, :content, 0, :text))
    end

    test "a server without task support answers -32601 for tasks methods" do
      server = Server.new(name: "plain", tools: [@echo_tool])
      response = server.handle(tasks_request(Methods::TASKS_GET, task_id: "x"))
      assert_equal(-32601, response.dig(:error, :code))
    end

    test "the removed experimental methods answer -32601" do
      ["tasks/result", "tasks/list"].each do |method|
        response = @server.handle(
          modern_request(method, { taskId: "x" }, capabilities: TASKS_CAPABILITY),
        )
        assert_equal(-32601, response.dig(:error, :code), "expected -32601 for #{method}")
      end
    end

    test "enabling tasks declares the extension capability" do
      assert_equal({}, @server.capabilities.dig(:extensions, Tasks::EXTENSION_ID))
    end

    test "server/discover advertises the tasks extension" do
      response = @server.handle({ jsonrpc: "2.0", id: 1, method: Methods::SERVER_DISCOVER })
      assert_equal({}, response.dig(:result, :capabilities, :extensions, Tasks::EXTENSION_ID))
    end

    test "declares the extension once alongside extensions declared with a String key" do
      capabilities = JSON.parse('{"tools":{},"extensions":{"com.example/feature":{}}}')
      server = Server.new(name: "tasks_test_server", capabilities: capabilities, task_augmentation: ->(_request) { true })

      response = JSON.parse(server.handle_json(JSON.generate({ jsonrpc: "2.0", id: 1, method: Methods::SERVER_DISCOVER })))
      assert_nil response["error"]
      assert_equal(
        { "com.example/feature" => {}, Tasks::EXTENSION_ID => {} },
        response.dig("result", "capabilities", "extensions"),
      )

      server.capabilities = capabilities
      assert_equal [:extensions], server.capabilities.keys.select { |key| key.to_s == "extensions" }
    end

    test "task_store without task_augmentation is rejected" do
      assert_raises(ArgumentError) do
        Server.new(name: "misconfigured", task_store: Object.new)
      end
    end

    test "a tool returning input_required parks the task and tasks/get inlines the requests" do
      server = build_server(tools: [greeting_tool])
      task_id = server.handle(greeting_call).dig(:result, :taskId)

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]

      assert_equal "input_required", result[:status]
      assert_equal "elicitation/create", result.dig(:inputRequests, "who", :method)
      refute result.key?(:result)
    end

    test "tasks/update resumes the work with the accumulated responses" do
      server = build_server(tools: [greeting_tool])
      task_id = server.handle(greeting_call).dig(:result, :taskId)

      response = server.handle(tasks_update(task_id, { "who" => { action: "accept", content: { name: "Koichi" } } }))
      assert_equal({ resultType: "complete" }, response[:result])

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "completed", result[:status]
      assert_equal "Hello, Koichi!", result.dig(:result, :content, 0, :text)
    end

    test "tasks/update ignores unknown keys and keeps partial sets parked" do
      two_answers = Tool.define(name: "two_answers") do |server_context:|
        responses = [server_context.input_response("first"), server_context.input_response("second")]
        if responses.all?
          Tool::Response.new([{ type: "text", text: responses.map { |r| r[:action] }.join("/") }])
        else
          Server::InputRequiredResult.new(
            input_requests: {
              "first" => { method: Methods::ELICITATION_CREATE, params: { message: "1?" } },
              "second" => { method: Methods::ELICITATION_CREATE, params: { message: "2?" } },
            },
          )
        end
      end
      server = build_server(tools: [two_answers])
      task_id = server.handle(tool_call(name: "two_answers", arguments: {}, capabilities: ELICITING_CAPABILITIES))
        .dig(:result, :taskId)

      server.handle(tasks_update(task_id, { "first" => { action: "accept" }, "bogus" => {} }))
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "input_required", result[:status]
      assert_equal ["second"], result[:inputRequests].keys

      server.handle(tasks_update(task_id, { "second" => { action: "decline" } }))
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "completed", result[:status]
      assert_equal "accept/decline", result.dig(:result, :content, 0, :text)
    end

    test "tasks/update on a task that is not input_required still acknowledges" do
      server = build_server(tools: [@echo_tool])
      task_id = server.handle(tool_call(text: "done", server: server)).dig(:result, :taskId)

      response = server.handle(tasks_update(task_id, { "any" => {} }))
      assert_equal({ resultType: "complete" }, response[:result])

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "completed", result[:status]
    end

    test "tasks/update with a non-object inputResponses answers -32602" do
      server = build_server(tools: [greeting_tool])
      task_id = server.handle(greeting_call).dig(:result, :taskId)

      request = modern_request(
        Methods::TASKS_UPDATE,
        { taskId: task_id, inputResponses: "nope" },
        capabilities: ELICITING_CAPABILITIES,
      )
      assert_equal(-32602, server.handle(request).dig(:error, :code))
    end

    test "tasks/update gating matches the other tasks methods" do
      server = build_server(tools: [greeting_tool])

      legacy = { jsonrpc: "2.0", id: 1, method: Methods::TASKS_UPDATE, params: { taskId: "x", inputResponses: {} } }
      assert_equal(-32601, server.handle(legacy).dig(:error, :code))

      undeclared = modern_request(Methods::TASKS_UPDATE, { taskId: "x", inputResponses: {} }, capabilities: {})
      assert_equal(-32021, server.handle(undeclared).dig(:error, :code))

      unknown = tasks_update("missing", {})
      assert_equal(-32602, server.handle(unknown).dig(:error, :code))
    end

    test "reusing an inputRequests key over the task lifetime fails the task" do
      greedy = Tool.define(name: "greedy") do |server_context:|
        server_context.input_response("who") # consume without progressing
        Server::InputRequiredResult.new(
          input_requests: { "who" => { method: Methods::ELICITATION_CREATE, params: {} } },
        )
      end
      server = build_server(tools: [greedy])
      task_id = server.handle(tool_call(name: "greedy", arguments: {}, capabilities: ELICITING_CAPABILITIES))
        .dig(:result, :taskId)

      server.handle(tasks_update(task_id, { "who" => { action: "accept" } }))

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "failed", result[:status]
      # A mistake of the tool, so the client is told no more than for any other exception.
      assert_equal "Internal error calling tool greedy", result.dig(:error, :data)
    end

    test "tasks/update is answered for the principal that created the task only" do
      alice = access_token(subject: "alice")
      bob = access_token(subject: "bob")
      server = build_server(tools: [greeting_tool])
      task_id = server.handle(greeting_call, auth_info: alice)
        .dig(:result, :taskId)

      [bob, nil].each do |other|
        error = server.handle(tasks_update(task_id, { "who" => { action: "accept", content: { name: "mallory" } } }), auth_info: other)[:error]

        assert_equal(-32602, error[:code])
        assert_equal "Task not found: #{task_id}", error[:message]
      end
      parked = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: alice)[:result]
      assert_equal "input_required", parked[:status]

      server.handle(tasks_update(task_id, { "who" => { action: "accept", content: { name: "alice" } } }), auth_info: alice)

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: alice)[:result]
      assert_equal "Hello, alice!", result.dig(:result, :content, 0, :text)
    end

    test "a re-run reads the answers of the original request together with those of tasks/update" do
      seen = []
      tool = Tool.define(name: "two_step") do |server_context:|
        seen << [server_context.input_response("first"), server_context.input_response("second")]
        next Tool::Response.new([{ type: "text", text: "done" }]) if server_context.input_response("second")

        Server::InputRequiredResult.new(
          input_requests: { "second" => { method: Methods::ELICITATION_CREATE, params: {} } },
        )
      end
      server = build_server(tools: [tool])
      request = tool_call(name: "two_step", arguments: {}, capabilities: ELICITING_CAPABILITIES)
      request[:params][:inputResponses] = { first: { action: "accept" } }
      task_id = server.handle(request).dig(:result, :taskId)

      server.handle(tasks_update(task_id, { "second" => { action: "decline" } }))

      assert_equal [{ action: "accept" }, nil], seen.first
      assert_equal [{ action: "accept" }, { action: "decline" }], seen.last
    end

    test "a re-run gets back the requestState the tool returned with its input_required result" do
      states = []
      tool = Tool.define(name: "stateful") do |server_context:|
        states << server_context.request_state
        next Tool::Response.new([{ type: "text", text: "done" }]) if server_context.input_response("who")

        Server::InputRequiredResult.new(
          input_requests: { "who" => { method: Methods::ELICITATION_CREATE, params: {} } },
          request_state: "step-2",
        )
      end
      server = build_server(tools: [tool])
      task_id = server.handle(tool_call(name: "stateful", arguments: {}, capabilities: ELICITING_CAPABILITIES))
        .dig(:result, :taskId)

      parked = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      server.handle(tasks_update(task_id, { "who" => { action: "accept" } }))

      assert_equal [nil, "step-2"], states
      # Inside a task the state stays on the server.
      refute parked.key?(:requestState)
    end

    test "a re-run gets no requestState when the latest input_required result carried none" do
      states = []
      tool = Tool.define(name: "two_rounds") do |server_context:|
        states << server_context.request_state
        if server_context.input_response("second")
          Tool::Response.new([{ type: "text", text: "done" }])
        elsif server_context.input_response("first")
          Server::InputRequiredResult.new(input_requests: { "second" => { method: Methods::ELICITATION_CREATE, params: {} } })
        else
          Server::InputRequiredResult.new(
            input_requests: { "first" => { method: Methods::ELICITATION_CREATE, params: {} } },
            request_state: "after-first",
          )
        end
      end
      server = build_server(tools: [tool])
      task_id = server.handle(tool_call(name: "two_rounds", arguments: {}, capabilities: ELICITING_CAPABILITIES))
        .dig(:result, :taskId)

      server.handle(tasks_update(task_id, { "first" => { action: "accept" } }))
      server.handle(tasks_update(task_id, { "second" => { action: "accept" } }))

      assert_equal [nil, "after-first", nil], states
    end

    test "a re-run does not start once the token the task was created with has expired" do
      runs = 0
      tool = Tool.define(name: "asking_once") do |server_context:|
        runs += 1
        next Tool::Response.new([{ type: "text", text: "done" }]) if server_context.input_response("who")

        Server::InputRequiredResult.new(
          input_requests: { "who" => { method: Methods::ELICITATION_CREATE, params: {} } },
        )
      end
      token = Server::OAuth::AccessToken.new(
        token: "short-lived", client_id: "app", subject: "alice", issuer: "https://as.example", expires_at: Time.now.to_i + 3600,
      )
      server = build_server(tools: [tool])
      task_id = server.handle(tool_call(name: "asking_once", arguments: {}, capabilities: ELICITING_CAPABILITIES), auth_info: token)
        .dig(:result, :taskId)

      token.stubs(:expired?).returns(true)
      server.handle(tasks_update(task_id, { "who" => { action: "accept" } }), auth_info: token)
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: token)[:result]

      assert_equal "failed", result[:status]
      assert_equal "The authorization the task was created with has expired", result.dig(:error, :data)
      assert_equal 1, runs
    end

    test "a requestState-only input_required result fails the task" do
      shedding = Tool.define(name: "shedding") do |**|
        Server::InputRequiredResult.new(request_state: "opaque")
      end
      server = build_server(tools: [shedding])
      task_id = server.handle(tool_call(name: "shedding", arguments: {})).dig(:result, :taskId)

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "failed", result[:status]
      assert_match(/requestState-only/, result.dig(:error, :data))
    end

    test "embedding a request for an undeclared client capability fails the task with -32021" do
      server = build_server(tools: [greeting_tool])
      # Tasks capability declared, elicitation NOT declared.
      task_id = server.handle(tool_call(name: "greeter", arguments: {})).dig(:result, :taskId)

      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "failed", result[:status]
      assert_equal(-32021, result.dig(:error, :code))
    end

    test "tasks/cancel while input_required cancels the task" do
      server = build_server(tools: [greeting_tool])
      task_id = server.handle(greeting_call).dig(:result, :taskId)

      server.handle(tasks_request(Methods::TASKS_CANCEL, task_id: task_id))
      result = server.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "cancelled", result[:status]

      # Late responses for the cancelled task are ignored but acknowledged.
      response = server.handle(tasks_update(task_id, { "who" => { action: "accept" } }))
      assert_equal({ resultType: "complete" }, response[:result])
    end

    test "server_context.cancelled? reflects cooperative task cancellation" do
      statuses = Queue.new
      observing_tool = Tool.define(name: "observer") do |server_context:|
        statuses << server_context.cancelled?
        server_context.task.request_cancel!
        statuses << server_context.cancelled?
        Tool::Response.new([{ type: "text", text: "done" }])
      end
      server = build_server(tools: [observing_tool])

      server.handle(tool_call(name: "observer", arguments: {}))

      refute(statuses.pop)
      assert(statuses.pop)
    end

    private

    # Runs each work block on demand instead of at submission, keeping tasks
    # in `working` until the test releases them.
    class GatedExecutor < Server::TaskExecutor
      def initialize
        super
        @blocks = Queue.new
      end

      def execute(&block)
        @blocks << block
      end

      def run!
        @blocks.pop.call until @blocks.empty?
      end
    end

    def build_server(tools:, augmentation: ->(_request) { true }, executor: Server::TaskExecutor::Synchronous.new)
      Server.new(
        name: "tasks_test_server",
        tools: tools,
        task_augmentation: augmentation,
        task_executor: executor,
      )
    end

    def tool_call(text: nil, name: "echo", arguments: nil, server: nil, capabilities: TASKS_CAPABILITY)
      arguments ||= { text: text }
      modern_request(Methods::TOOLS_CALL, { name: name, arguments: arguments }, capabilities: capabilities)
    end

    def access_token(subject:, client_id: "app", issuer: "https://as.example")
      Server::OAuth::AccessToken.new(token: "token-of-#{subject}", client_id: client_id, subject: subject, issuer: issuer)
    end

    def tasks_request(method, task_id:)
      modern_request(method, { taskId: task_id }, capabilities: TASKS_CAPABILITY)
    end

    def tasks_update(task_id, input_responses)
      modern_request(Methods::TASKS_UPDATE, { taskId: task_id, inputResponses: input_responses }, capabilities: ELICITING_CAPABILITIES)
    end

    # A tool that needs one elicitation answer before it can finish, exercising the SEP-2663 `input_required`/`tasks/update` replay loop.
    def greeting_tool
      @greeting_tool ||= Tool.define(name: "greeter") do |server_context:|
        answer = server_context.input_response("who")
        if answer
          Tool::Response.new([{ type: "text", text: "Hello, #{answer.dig(:content, :name)}!" }])
        else
          Server::InputRequiredResult.new(
            input_requests: {
              "who" => { method: Methods::ELICITATION_CREATE, params: { message: "Who should I greet?" } },
            },
          )
        end
      end
    end

    def greeting_call
      tool_call(name: "greeter", arguments: {}, capabilities: ELICITING_CAPABILITIES)
    end

    # Builds a request carrying the SEP-2575 modern `_meta` envelope.
    def modern_request(method, params, version: "2026-07-28", capabilities: {})
      {
        jsonrpc: "2.0",
        method: method,
        id: 1,
        params: params.merge(
          _meta: {
            "io.modelcontextprotocol/protocolVersion": version,
            "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
            "io.modelcontextprotocol/clientCapabilities": capabilities,
          },
        ),
      }
    end
  end
end
