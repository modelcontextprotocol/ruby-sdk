# frozen_string_literal: true

require "test_helper"
require "timeout"

module MCP
  class ServerTest < ActiveSupport::TestCase
    include InstrumentationTestHelper
    include InitializeParamsTestHelper
    include DeprecationWarningTestHelper
    setup do
      @tool = Tool.define(
        name: "test_tool",
        title: "Test tool",
        description: "A test tool",
        meta: { foo: "bar" },
      )

      @tool_that_raises = Tool.define(
        name: "tool_that_raises",
        title: "Tool that raises",
        description: "A tool that raises",
        input_schema: { type: "object", properties: { message: { type: "string" } }, required: ["message"] },
      ) { raise StandardError, "Tool error" }

      @tool_with_no_args = Tool.define(
        name: "tool_with_no_args",
        title: "Tool with no args",
        description: "This tool performs specific functionality...",
        annotations: {
          read_only_hint: true,
        },
      ) do
        Tool::Response.new([{ type: "text", content: "OK" }])
      end

      @prompt = Prompt.define(
        name: "test_prompt",
        title: "Test Prompt",
        description: "Test prompt",
        arguments: [
          Prompt::Argument.new(name: "test_argument", description: "Test argument", required: true),
        ],
      ) do
        Prompt::Result.new(
          description: "Hello, world!",
          messages: [
            Prompt::Message.new(role: "user", content: Content::Text.new("Hello, world!")),
          ],
        )
      end

      @resource = Resource.new(
        uri: "https://test_resource.invalid",
        name: "test-resource",
        title: "Test Resource",
        description: "Test resource",
        icons: [{ mimeType: "image/png", sizes: ["48x48", "96x96"], src: "https://example.com", theme: "light" }],
        mime_type: "text/plain",
      )

      @resource_template = ResourceTemplate.new(
        uri_template: "https://test_resource.invalid/{id}",
        name: "test-resource",
        title: "Test Resource",
        description: "Test resource",
        icons: [{ mimeType: "image/png", sizes: ["48x48", "96x96"], src: "https://example.com", theme: "light" }],
        mime_type: "text/plain",
      )

      @server_name = "test_server"
      configuration = MCP::Configuration.new
      configuration.instrumentation_callback = instrumentation_helper.callback

      @server = Server.new(
        description: "Test server",
        icons: [{ mimeType: "image/png", sizes: ["48x48", "96x96"], src: "https://example.com", theme: "light" }],
        name: @server_name,
        title: "Example Server Display Name",
        version: "1.2.3",
        instructions: "Optional instructions for the client",
        tools: [@tool, @tool_that_raises],
        prompts: [@prompt],
        resources: [@resource],
        resource_templates: [@resource_template],
        configuration: configuration,
      )
    end

    # https://modelcontextprotocol.io/specification/latest/basic/utilities/ping#behavior-requirements
    test "#handle ping request returns empty response" do
      request = {
        jsonrpc: "2.0",
        method: "ping",
        id: "123",
      }

      response = @server.handle(request)
      assert_equal(
        {
          jsonrpc: "2.0",
          id: "123",
          result: {},
        },
        response,
      )
      assert_instrumentation_data({ method: "ping" })
    end

    test "#handle_json ping request returns empty response" do
      request = JSON.generate({
        jsonrpc: "2.0",
        method: "ping",
        id: "123",
      })

      response = JSON.parse(@server.handle_json(request), symbolize_names: true)
      assert_equal(
        {
          jsonrpc: "2.0",
          id: "123",
          result: {},
        },
        response,
      )
      assert_instrumentation_data({ method: "ping" })
    end

    test "#handle_json leaves the id out of an error response when the request id cannot be read" do
      # The MCP schema types the id of an error response as an optional string or integer, where JSON-RPC 2.0
      # puts a null; the TypeScript client refuses a null there at schema validation.
      json = @server.handle_json({ jsonrpc: "2.0", id: true, method: "ping" }.to_json)

      refute_includes json, '"id"'
      assert_equal(-32600, JSON.parse(json).dig("error", "code"))
    end

    test "#handle server/discover returns supported versions, capabilities, server info, and instructions" do
      response = @server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })
      result = response[:result]

      assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, result[:supportedVersions]
      # Without a `subscriptions/listen`-serving transport, the `listChanged` flags are
      # stripped from the advertised capabilities (see the dedicated tests below).
      assert_equal @server.capabilities.keys, result[:capabilities].keys
      # Per the finalized spec (PR #3002), the server identity is the optional `_meta` stamp,
      # not a top-level `serverInfo` field.
      assert_equal @server_name, result.dig(:_meta, RequestEnvelope::SERVER_INFO_META_KEY, :name)
      assert_equal "1.2.3", result.dig(:_meta, RequestEnvelope::SERVER_INFO_META_KEY, :version)
      refute result.key?(:serverInfo)
      assert_equal "Optional instructions for the client", result[:instructions]
    end

    test "#handle server/discover strips listChanged and subscribe flags without a listen-serving transport" do
      server = Server.new(name: "discover_test", capabilities: {
        tools: { listChanged: true },
        resources: { listChanged: true, subscribe: true },
        logging: {},
      })

      result = server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })[:result]

      assert_equal({ tools: {}, resources: {}, logging: {} }, result[:capabilities])
    end

    test "#handle server/discover keeps listChanged flags when the transport serves subscriptions/listen" do
      server = Server.new(name: "discover_test", capabilities: { tools: { listChanged: true } })
      transport = mock
      transport.stubs(:serves_subscriptions_listen?).returns(true)
      server.transport = transport

      result = server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })[:result]

      assert_equal({ tools: { listChanged: true } }, result[:capabilities])
    end

    test "#handle initialize strips listChanged and subscribe flags on a transport that delivers no notifications" do
      # A stateless transport drops every notification, so the handshake must not promise them, as `server/discover`
      # already does not when `subscriptions/listen` is not served.
      server = Server.new(name: "handshake_test", capabilities: {
        tools: { listChanged: true },
        resources: { listChanged: true, subscribe: true },
        logging: {},
      })
      transport = mock
      transport.stubs(:delivers_notifications?).returns(false)
      server.transport = transport

      result = server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })[:result]

      assert_equal({ tools: {}, resources: {}, logging: {} }, result[:capabilities])
    end

    test "#handle initialize keeps the flags on a transport that delivers notifications or does not say" do
      capabilities = { tools: { listChanged: true }, resources: { listChanged: true, subscribe: true } }
      delivering = mock
      delivering.stubs(:delivers_notifications?).returns(true)

      [delivering, mock].each do |transport|
        server = Server.new(name: "handshake_test", capabilities: capabilities)
        server.transport = transport

        result = server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })[:result]

        assert_equal capabilities, result[:capabilities]
      end
    end

    test "#handle initialize strips the flags of a Capabilities builder without changing the configured capabilities" do
      capabilities = Server::Capabilities.new
      capabilities.support_tools_list_changed
      capabilities.support_resources_subscribe
      server = Server.new(name: "handshake_test", capabilities: capabilities)
      transport = mock
      transport.stubs(:delivers_notifications?).returns(false)
      server.transport = transport

      result = server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })[:result]

      assert_equal({ tools: {}, resources: {} }, result[:capabilities])
      assert_equal({ tools: { listChanged: true }, resources: { subscribe: true } }, server.capabilities)
    end

    test "#handle initialize strips string-keyed flags on a transport that delivers no notifications" do
      server = Server.new(name: "handshake_test", capabilities: { "tools" => { "listChanged" => true }, "logging" => {} })
      transport = mock
      transport.stubs(:delivers_notifications?).returns(false)
      server.transport = transport

      result = server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })[:result]

      assert_equal({ "tools" => {}, "logging" => {} }, result[:capabilities])
    end

    test "#handle server/discover responds before initialize and regardless of capabilities" do
      # Per SEP-2575, discovery is sessionless: no prior `initialize`, no capability gate.
      server = Server.new(name: "discover_test", capabilities: {})

      response = server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })

      assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, response.dig(:result, :supportedVersions)
    end

    test "#handle server/discover does not mark the session initialized" do
      session = ServerSession.new(server: @server, transport: mock)

      @server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 }, session: session)

      refute_predicate session, :initialized?
      # `initialize` must still succeed afterwards.
      response = @server.handle(
        { jsonrpc: "2.0", method: "initialize", id: 2, params: initialize_params },
        session: session,
      )
      refute_nil response[:result]
    end

    test "#handle server/discover omits instructions when the server has none" do
      server = Server.new(name: "discover_test")

      response = server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })

      refute response[:result].key?(:instructions)
    end

    test "#handle server/discover always carries the required cache hints with spec defaults" do
      # Unlike the opt-in SEP-2549 hints on list/read results, `ttlMs`/`cacheScope`
      # are REQUIRED on `DiscoverResult`.
      server = Server.new(name: "discover_test")

      result = server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })[:result]

      assert_equal 0, result[:ttlMs]
      assert_equal "private", result[:cacheScope]
    end

    test "#handle server/discover reuses the configured SEP-2549 cache hints" do
      server = Server.new(name: "discover_test", ttl_ms: 3_600_000, cache_scope: "public")

      result = server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })[:result]

      assert_equal 3_600_000, result[:ttlMs]
      assert_equal "public", result[:cacheScope]
    end

    test "#define_custom_method raises for server/discover" do
      assert_raises(Server::MethodAlreadyDefinedError) do
        @server.define_custom_method(method_name: "server/discover") { {} }
      end
    end

    test "UnsupportedProtocolVersionError surfaces as -32022 with the SEP-2575 data shape" do
      server = Server.new(name: "error_test", tools: [TestTool])
      server.define_tool(name: "unsupported_version_tool") do
        raise Server::UnsupportedProtocolVersionError, "1900-01-01"
      end

      response = server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "unsupported_version_tool" },
      })

      assert_equal ErrorCodes::UNSUPPORTED_PROTOCOL_VERSION, response.dig(:error, :code)
      assert_equal "Unsupported protocol version", response.dig(:error, :message)
      assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, response.dig(:error, :data, :supported)
      assert_equal "1900-01-01", response.dig(:error, :data, :requested)
    end

    test "UnsupportedProtocolVersionError reports an unknown requested version" do
      error = Server::UnsupportedProtocolVersionError.new(nil)

      assert_equal "unknown", error.error_data[:requested]
    end

    test "UnsupportedProtocolVersionError accepts a symbol-keyed request Hash on every Ruby version" do
      # On Ruby 2.7, a keyword parameter in `initialize` would make the trailing symbol-keyed Hash split
      # into keywords and raise an ArgumentError.
      request = { name: "echo", arguments: {}, _meta: {} }

      error = Server::UnsupportedProtocolVersionError.new("1900-01-01", request)

      assert_equal "1900-01-01", error.error_data[:requested]
      assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, error.error_data[:supported]
    end

    test "MissingRequiredClientCapabilityError surfaces as -32021 with the SEP-2575 data shape" do
      server = Server.new(name: "error_test", tools: [TestTool])
      server.define_tool(name: "missing_capability_tool") do
        raise Server::MissingRequiredClientCapabilityError, { elicitation: {} }
      end

      response = server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "missing_capability_tool" },
      })

      assert_equal ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, response.dig(:error, :code)
      assert_equal "Missing required client capability", response.dig(:error, :message)
      assert_equal({ elicitation: {} }, response.dig(:error, :data, :requiredCapabilities))
    end

    test "#handle tools/call with a modern envelope exposes per-request client data without touching the session" do
      server = Server.new(name: "modern_test", tools: [])
      received = nil
      server.define_tool(name: "modern_tool") do |server_context:|
        received = {
          modern: server_context.modern?,
          client_info: server_context.client_info,
          client_capabilities: server_context.client_capabilities,
          protocol_version: server_context.protocol_version,
        }
        Tool::Response.new([{ type: "text", text: "ok" }])
      end
      session = ServerSession.new(server: server, transport: mock)

      response = server.handle(
        modern_request("tools/call", { name: "modern_tool", arguments: {} }, capabilities: { elicitation: {} }),
        session: session,
      )

      refute_nil response[:result]
      assert received[:modern]
      assert_equal({ name: "modern_client", version: "2.0" }, received[:client_info])
      assert_equal({ elicitation: {} }, received[:client_capabilities])
      assert_equal "2026-07-28", received[:protocol_version]
      # Per SEP-2575, servers MUST NOT infer client state from prior requests, so nothing is stored.
      assert_nil session.client
      refute_predicate session, :initialized?
    end

    test "#handle tools/call with an unsupported envelope version returns -32022" do
      server = Server.new(name: "modern_test", tools: [])
      called = false
      server.define_tool(name: "modern_tool") do
        called = true
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      response = server.handle(modern_request("tools/call", { name: "modern_tool" }, version: "2027-01-01"))

      refute called
      assert_equal ErrorCodes::UNSUPPORTED_PROTOCOL_VERSION, response.dig(:error, :code)
      assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, response.dig(:error, :data, :supported)
      assert_equal "2027-01-01", response.dig(:error, :data, :requested)
    end

    test "#handle rejects a claimed but incomplete envelope with -32602 naming the missing key" do
      # A request carrying the `protocolVersion` claim key must be validated, never silently served as legacy:
      # the spec maps missing required envelope fields to Invalid params, and the TypeScript and Python classifiers
      # answer the same way.
      server = Server.new(name: "modern_test", tools: [])
      server.define_tool(name: "modern_tool") { Tool::Response.new([{ type: "text", text: "ok" }]) }

      response = server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: {
          name: "modern_tool",
          arguments: {},
          _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" },
        },
      })

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, response.dig(:error, :code)
      assert_includes response.dig(:error, :message), "io.modelcontextprotocol/clientCapabilities"
    end

    test "#handle serves an envelope without the optional clientInfo" do
      # `clientInfo` became optional after the SEP was finalized (spec PR #3002).
      server = Server.new(name: "modern_test", tools: [])
      received_context = nil
      server.define_tool(name: "modern_tool") do |server_context:|
        received_context = server_context
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      response = server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: {
          name: "modern_tool",
          arguments: {},
          _meta: {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": { elicitation: {} },
          },
        },
      })

      refute_nil response[:result]
      assert_predicate received_context, :modern?
      assert_nil received_context.client_info
      assert_equal({ elicitation: {} }, received_context.client_capabilities)
    end

    test "#handle requires the envelope for requests on a modern-locked session" do
      server = Server.new(name: "modern_test", tools: [])
      server.define_tool(name: "modern_tool") { Tool::Response.new([{ type: "text", text: "ok" }]) }
      session = ServerSession.new(server: server, transport: mock, era: :modern)

      response = server.handle(
        { jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "modern_tool" } },
        session: session,
      )

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, response.dig(:error, :code)
      assert_includes response.dig(:error, :message), "io.modelcontextprotocol/protocolVersion"
    end

    test "#handle rejects removed lifecycle methods on a modern-locked session with -32601" do
      session = ServerSession.new(server: @server, transport: mock, era: :modern)

      Methods::MODERN_REMOVED_METHODS.each_with_index do |method, index|
        response = @server.handle(
          { jsonrpc: "2.0", method: method, id: index + 1 },
          session: session,
        )

        assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, response.dig(:error, :code), "expected -32601 for #{method}"
        assert_equal index + 1, response[:id], "expected the request id to be preserved for #{method}"
      end
    end

    test "#handle rejects removed lifecycle methods carrying the envelope before the era locks" do
      # `StdioTransport` locks the era only after a response succeeds, so the first request of a connection
      # arrives with `era == nil`. The envelope on the request is what identifies it as modern there.
      Methods::MODERN_REMOVED_METHODS.each do |method|
        session = ServerSession.new(server: @server, transport: mock)

        response = @server.handle(modern_request(method, {}), session: session)

        assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, response.dig(:error, :code), "expected -32601 for #{method}"
      end
    end

    test "#handle does not let an enveloped initialize lock the era before it is settled" do
      # Serving it would negotiate the legacy lifecycle for a request that declared the modern one,
      # pinning the connection to the wrong era for its whole lifetime.
      session = ServerSession.new(server: @server, transport: mock)

      @server.handle(modern_request("initialize", initialize_params), session: session)

      assert_nil session.era
      refute_predicate session, :initialized?
    end

    test "#handle serves an enveloped method the modern lifecycle keeps before the era locks" do
      session = ServerSession.new(server: @server, transport: mock)

      response = @server.handle(modern_request("tools/list", {}), session: session)

      refute_nil response[:result]
    end

    test "#handle counter-offers the latest handshake version for a modern initialize request and locks the legacy era" do
      # Per the SEP-2575 era model, the handshake never lands on a modern version: the client is
      # counter-offered 2025-11-25 and the connection proceeds on the legacy lifecycle it selected.
      session = ServerSession.new(server: @server, transport: mock)

      response = @server.handle(
        {
          jsonrpc: "2.0",
          method: "initialize",
          id: 1,
          params: initialize_params(protocolVersion: "2026-07-28"),
        },
        session: session,
      )

      assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, response.dig(:result, :protocolVersion)
      assert_equal :legacy, session.era
    end

    test "#handle server/discover requires the envelope on a modern-locked session" do
      # The 2026-07-28 conformance requirements reject an envelope-less `server/discover`
      # on the modern era with -32602 (SEP-2575).
      session = ServerSession.new(server: @server, transport: mock, era: :modern)

      response = @server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 }, session: session)

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, response.dig(:error, :code)
    end

    test "#handle server/discover succeeds without an envelope outside the modern era" do
      response = @server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })

      refute_nil response[:result]
    end

    test "#handle tools/call enforces require_client_capability! from the envelope" do
      server = Server.new(name: "modern_test", tools: [])
      server.define_tool(name: "guarded_tool") do |server_context:|
        server_context.require_client_capability!(:elicitation, :form)
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      declared = server.handle(
        modern_request("tools/call", { name: "guarded_tool" }, capabilities: { elicitation: { form: {} } }),
      )
      undeclared = server.handle(modern_request("tools/call", { name: "guarded_tool" }))

      refute_nil declared[:result]
      assert_equal ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, undeclared.dig(:error, :code)
      assert_equal(
        { elicitation: { form: {} } },
        undeclared.dig(:error, :data, :requiredCapabilities),
      )
    end

    test "#handle tools/call serializes an input_required result on a modern request" do
      server = Server.new(name: "mrtr_test", tools: [])
      server.define_tool(name: "mrtr_tool") do |server_context:|
        if server_context.input_responses
          Tool::Response.new([{ type: "text", text: "done" }])
        else
          Server::InputRequiredResult.new(
            input_requests: { region: { method: "elicitation/create", params: { message: "Which region?" } } },
            request_state: "state-1",
          )
        end
      end

      response = server.handle(
        modern_request("tools/call", { name: "mrtr_tool" }, capabilities: { elicitation: { form: {} } }),
      )
      result = response[:result]

      assert_equal "input_required", result[:resultType]
      assert_equal "state-1", result[:requestState]
      assert_equal(
        { method: "elicitation/create", params: { message: "Which region?" } },
        result.dig(:inputRequests, "region"),
      )
    end

    test "#handle tools/call retry leg exposes input responses and request state to the handler" do
      server = Server.new(name: "mrtr_test", tools: [])
      seen = nil
      server.define_tool(name: "mrtr_tool") do |server_context:|
        seen = {
          input_responses: server_context.input_responses,
          request_state: server_context.request_state,
          region: server_context.input_response(:region),
        }
        Tool::Response.new([{ type: "text", text: "done" }])
      end

      request = modern_request("tools/call", {
        name: "mrtr_tool",
        arguments: {},
        inputResponses: { region: { action: "accept", content: { value: "us-east-1" } } },
        requestState: "state-1",
      })
      response = server.handle(request)

      refute_nil response[:result]
      assert_equal "state-1", seen[:request_state]
      assert_equal({ action: "accept", content: { value: "us-east-1" } }, seen[:region])
      assert_equal seen[:region], seen[:input_responses][:region]
    end

    test "#handle rejects an input_required result on a legacy request with an internal error" do
      # The result type exists only in the 2026-07-28 lifecycle: pre-2026 clients treat
      # an unknown resultType as a final result, so it must never reach them.
      server = Server.new(name: "mrtr_test", tools: [])
      server.define_tool(name: "mrtr_tool") do
        Server::InputRequiredResult.new(request_state: "state-1")
      end

      response = server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: { name: "mrtr_tool" },
      })

      assert_equal JsonRpcHandler::ErrorCode::INTERNAL_ERROR, response.dig(:error, :code)
    end

    test "#handle rejects an input_required result whose embedded requests exceed declared capabilities" do
      server = Server.new(name: "mrtr_test", tools: [])
      server.define_tool(name: "mrtr_tool") do
        Server::InputRequiredResult.new(input_requests: {
          region: { method: "elicitation/create", params: { message: "?" } },
          roots: { method: "roots/list" },
        })
      end

      response = server.handle(modern_request("tools/call", { name: "mrtr_tool" }, capabilities: {}))

      assert_equal ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, response.dig(:error, :code)
      assert_equal(
        { elicitation: { form: {} }, roots: {} },
        response.dig(:error, :data, :requiredCapabilities),
      )
    end

    test "#handle tools/call input_required bypasses output schema validation" do
      configuration = Configuration.new(validate_tool_call_results: true)
      server = Server.new(name: "mrtr_test", tools: [], configuration: configuration)
      server.define_tool(name: "mrtr_tool", output_schema: { properties: { value: { type: "string" } }, required: ["value"] }) do
        Server::InputRequiredResult.new(request_state: "state-1")
      end

      response = server.handle(modern_request("tools/call", { name: "mrtr_tool" }))

      assert_equal "input_required", response.dig(:result, :resultType)
    end

    test "#handle seals and unseals requestState transparently when request_state_security is set" do
      security = Server::RequestStateSecurity.new(key: "k" * 32)
      server = Server.new(name: "mrtr_test", tools: [], request_state_security: security)
      seen_state = nil
      server.define_tool(name: "mrtr_tool") do |server_context:|
        if server_context.request_state
          seen_state = server_context.request_state
          Tool::Response.new([{ type: "text", text: "done" }])
        else
          Server::InputRequiredResult.new(request_state: "plain-state")
        end
      end

      first = server.handle(modern_request("tools/call", { name: "mrtr_tool", arguments: {} }))
      sealed = first.dig(:result, :requestState)

      assert sealed.start_with?("v1.")
      refute_equal "plain-state", sealed

      retry_response = server.handle(modern_request("tools/call", {
        name: "mrtr_tool",
        arguments: {},
        requestState: sealed,
      }))

      refute_nil retry_response[:result]
      # The handler reads the plaintext it originally wrote.
      assert_equal "plain-state", seen_state
    end

    test "#handle rejects a tampered or cross-call requestState echo with -32602" do
      security = Server::RequestStateSecurity.new(key: "k" * 32)
      server = Server.new(name: "mrtr_test", tools: [], request_state_security: security)
      server.define_tool(name: "mrtr_tool") do |server_context:|
        if server_context.request_state
          Tool::Response.new([{ type: "text", text: "done" }])
        else
          Server::InputRequiredResult.new(request_state: "plain-state")
        end
      end

      first = server.handle(modern_request("tools/call", { name: "mrtr_tool", arguments: {} }))
      sealed = first.dig(:result, :requestState)

      tampered = server.handle(modern_request("tools/call", {
        name: "mrtr_tool",
        arguments: {},
        requestState: sealed.sub("v1.", "v1.x"),
      }))
      # Different arguments than the sealing call: the digest claim no longer matches.
      cross_call = server.handle(modern_request("tools/call", {
        name: "mrtr_tool",
        arguments: { other: true },
        requestState: sealed,
      }))

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, tampered.dig(:error, :code)
      assert_equal "Invalid or expired requestState", tampered.dig(:error, :message)
      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, cross_call.dig(:error, :code)
    end

    test "#handle rejects a requestState of one resource on another whatever name the params carry" do
      security = Server::RequestStateSecurity.new(key: "k" * 32)
      server = Server.new(name: "mrtr_test", request_state_security: security)
      server.resources_read_handler do |params, server_context:|
        if server_context.request_state
          [{ uri: params[:uri], text: "contents" }]
        else
          Server::InputRequiredResult.new(request_state: "confirmed")
        end
      end

      first = server.handle(modern_request("resources/read", { uri: "doc://public", name: "same" }))
      sealed = first.dig(:result, :requestState)
      same_resource = server.handle(modern_request("resources/read", { uri: "doc://public", name: "other", requestState: sealed }))
      other_resource = server.handle(modern_request("resources/read", { uri: "doc://secret", name: "same", requestState: sealed }))

      refute_nil same_resource[:result]
      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, other_resource.dig(:error, :code)
      assert_equal "Invalid or expired requestState", other_resource.dig(:error, :message)
    end

    test "#handle rejects a requestState echoed by a different authenticated principal" do
      security = Server::RequestStateSecurity.new(key: "k" * 32)
      server = Server.new(name: "mrtr_test", tools: [], request_state_security: security)
      seen_states = []
      server.define_tool(name: "mrtr_tool") do |server_context:|
        if server_context.request_state
          seen_states << [server_context.auth_info.subject, server_context.request_state]
          Tool::Response.new([{ type: "text", text: "done" }])
        else
          Server::InputRequiredResult.new(request_state: "state of #{server_context.auth_info.subject}")
        end
      end
      alice = Server::OAuth::AccessToken.new(token: "a", client_id: "app", issuer: "https://as.example", subject: "alice")
      bob = Server::OAuth::AccessToken.new(token: "b", client_id: "app", issuer: "https://as.example", subject: "bob")

      first = server.handle(modern_request("tools/call", { name: "mrtr_tool", arguments: {} }), auth_info: alice)
      sealed = first.dig(:result, :requestState)
      echo = modern_request("tools/call", { name: "mrtr_tool", arguments: {}, requestState: sealed })

      from_bob = server.handle(echo, auth_info: bob)
      unauthenticated = server.handle(echo)
      # A refreshed access token of the same principal still resumes the call.
      refreshed = Server::OAuth::AccessToken.new(token: "a2", client_id: "app", issuer: "https://as.example", subject: "alice")
      from_alice = server.handle(echo, auth_info: refreshed)

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, from_bob.dig(:error, :code)
      assert_equal "Invalid or expired requestState", from_bob.dig(:error, :message)
      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, unauthenticated.dig(:error, :code)
      refute_nil from_alice[:result]
      assert_equal [["alice", "state of alice"]], seen_states
    end

    test "#handle rejects a requestState sealed without a principal once the caller is authenticated" do
      security = Server::RequestStateSecurity.new(key: "k" * 32)
      server = Server.new(name: "mrtr_test", tools: [], request_state_security: security)
      server.define_tool(name: "mrtr_tool") do |server_context:|
        next Tool::Response.new([{ type: "text", text: "done" }]) if server_context.request_state

        Server::InputRequiredResult.new(request_state: "plain-state")
      end
      alice = Server::OAuth::AccessToken.new(token: "a", subject: "alice")

      first = server.handle(modern_request("tools/call", { name: "mrtr_tool", arguments: {} }))
      sealed = first.dig(:result, :requestState)
      echo = modern_request("tools/call", { name: "mrtr_tool", arguments: {}, requestState: sealed })

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, server.handle(echo, auth_info: alice).dig(:error, :code)
      refute_nil server.handle(echo)[:result]
    end

    test "#handle binds requestState to the principal a custom bind_principal derives from server_context" do
      security = Server::RequestStateSecurity.new(
        key: "k" * 32,
        bind_principal: ->(server_context:, **) { server_context[:user_id].to_s },
      )
      build = ->(user_id) do
        server = Server.new(name: "mrtr_test", tools: [], request_state_security: security, server_context: { user_id: user_id })
        server.define_tool(name: "mrtr_tool") do |server_context:|
          next Tool::Response.new([{ type: "text", text: "done" }]) if server_context.request_state

          Server::InputRequiredResult.new(request_state: "plain-state")
        end
        server
      end

      first = build.call(1).handle(modern_request("tools/call", { name: "mrtr_tool", arguments: {} }))
      echo = modern_request("tools/call", { name: "mrtr_tool", arguments: {}, requestState: first.dig(:result, :requestState) })

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, build.call(2).handle(echo).dig(:error, :code)
      refute_nil build.call(1).handle(echo)[:result]
    end

    test "#handle re-seals each round of requestState for the same principal" do
      security = Server::RequestStateSecurity.new(key: "k" * 32)
      server = Server.new(name: "mrtr_test", tools: [], request_state_security: security)
      server.define_tool(name: "mrtr_tool") do |server_context:|
        round = server_context.request_state.to_i
        next Tool::Response.new([{ type: "text", text: "done" }]) if round == 2

        Server::InputRequiredResult.new(request_state: (round + 1).to_s)
      end
      alice = Server::OAuth::AccessToken.new(token: "a", subject: "alice")
      bob = Server::OAuth::AccessToken.new(token: "b", subject: "bob")
      params = { name: "mrtr_tool", arguments: {} }

      first = server.handle(modern_request("tools/call", params), auth_info: alice)
      second = server.handle(modern_request("tools/call", params.merge(requestState: first.dig(:result, :requestState))), auth_info: alice)
      last_echo = modern_request("tools/call", params.merge(requestState: second.dig(:result, :requestState)))

      assert_equal "input_required", second.dig(:result, :resultType)
      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, server.handle(last_echo, auth_info: bob).dig(:error, :code)
      refute_nil server.handle(last_echo, auth_info: alice)[:result]
    end

    test "#handle fails closed and reports when bind_principal raises" do
      reported = []
      configuration = Configuration.new(exception_reporter: ->(exception, _context) { reported << exception })
      failing = false
      security = Server::RequestStateSecurity.new(
        key: "k" * 32,
        bind_principal: ->(**) { failing ? raise("lookup failed") : "alice" },
      )
      server = Server.new(name: "mrtr_test", tools: [], request_state_security: security, configuration: configuration)
      handler_runs = 0
      server.define_tool(name: "mrtr_tool") do |server_context:|
        handler_runs += 1
        next Tool::Response.new([{ type: "text", text: "done" }]) if server_context.request_state

        Server::InputRequiredResult.new(request_state: "plain-state")
      end

      first = server.handle(modern_request("tools/call", { name: "mrtr_tool", arguments: {} }))
      failing = true
      on_unseal = server.handle(modern_request("tools/call", {
        name: "mrtr_tool",
        arguments: {},
        requestState: first.dig(:result, :requestState),
      }))
      on_seal = server.handle(modern_request("tools/call", { name: "mrtr_tool", arguments: {} }))

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, on_unseal.dig(:error, :code)
      assert_equal "Invalid or expired requestState", on_unseal.dig(:error, :message)
      assert_equal JsonRpcHandler::ErrorCode::INTERNAL_ERROR, on_seal.dig(:error, :code)
      refute_includes on_seal.to_s, "lookup failed"
      assert_nil on_seal[:result]
      assert_equal 2, handler_runs
      assert_equal 2, reported.size
      assert(reported.all? { |exception| exception.is_a?(Server::RequestStateSecurity::PrincipalBindingError) })
    end

    test "#handle passes requestState through untouched without request_state_security" do
      server = Server.new(name: "mrtr_test", tools: [])
      seen_state = nil
      server.define_tool(name: "mrtr_tool") do |server_context:|
        seen_state = server_context.request_state
        Tool::Response.new([{ type: "text", text: "done" }])
      end

      server.handle(modern_request("tools/call", { name: "mrtr_tool", requestState: "raw-state" }))

      assert_equal "raw-state", seen_state
    end

    test "#handle prompts/get serializes an input_required result on a modern request" do
      server = Server.new(name: "mrtr_test")
      server.define_prompt(name: "mrtr_prompt", arguments: []) do |_args, server_context:|
        server_context.request_state # participates via server_context:
        Server::InputRequiredResult.new(request_state: "prompt-state")
      end

      response = server.handle(modern_request("prompts/get", { name: "mrtr_prompt", arguments: {} }))

      assert_equal "input_required", response.dig(:result, :resultType)
      assert_equal "prompt-state", response.dig(:result, :requestState)
    end

    test "#handle resources/read passes an input_required result through unwrapped and without cache hints" do
      server = Server.new(name: "mrtr_test", ttl_ms: 5000, cache_scope: "public")
      server.resources_read_handler do |_params, server_context:|
        server_context.request_state
        Server::InputRequiredResult.new(request_state: "resource-state")
      end

      response = server.handle(modern_request("resources/read", { uri: "file:///pending.txt" }))
      result = response[:result]

      assert_equal "input_required", result[:resultType]
      assert_equal "resource-state", result[:requestState]
      refute result.key?(:contents)
      refute result.key?(:ttlMs)
      refute result.key?(:cacheScope)
    end

    test "#handle resources/read passes an input_required result of a class-based resource or template through unwrapped" do
      ask = ->(server_context) do
        answer = server_context.input_response("who")
        next answer.dig(:content, :name) if answer

        Server::InputRequiredResult.new(
          input_requests: { "who" => { method: Methods::ELICITATION_CREATE, params: { message: "Who?" } } },
        )
      end
      reply = ->(uri, answer) do
        answer.is_a?(String) ? [Resource::TextContents.new(uri: uri, mime_type: "text/plain", text: "For #{answer}")] : answer
      end
      server = Server.new(name: "mrtr_test", ttl_ms: 5000, cache_scope: "public")
      server.define_resource(uri: "report://mine", name: "report") do |server_context:|
        reply.call("report://mine", ask.call(server_context))
      end
      server.define_resource_template(uri_template: "report://{month}/summary", name: "summary") do |month:, server_context:|
        reply.call("report://#{month}/summary", ask.call(server_context))
      end
      capabilities = { elicitation: { form: {} } }

      ["report://mine", "report://june/summary"].each do |uri|
        result = server.handle(modern_request("resources/read", { uri: uri }, capabilities: capabilities))[:result]

        assert_equal "input_required", result[:resultType]
        assert_equal({ "who" => { method: "elicitation/create", params: { message: "Who?" } } }, result[:inputRequests])
        refute result.key?(:contents)
        refute result.key?(:ttlMs)
        refute result.key?(:cacheScope)

        input_responses = { who: { action: "accept", content: { name: "Ruby" } } }
        retried = server.handle(
          modern_request("resources/read", { uri: uri, inputResponses: input_responses }, capabilities: capabilities),
        )[:result]

        assert_equal "complete", retried[:resultType]
        assert_equal [{ uri: uri, mimeType: "text/plain", text: "For Ruby" }], retried[:contents]
        assert_equal "private", retried[:cacheScope]

        undeclared = server.handle(modern_request("resources/read", { uri: uri }))

        assert_equal ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, undeclared.dig(:error, :code)
      end
    end

    test "ServerSession locks the legacy era on mark_initialized! and refuses to flip eras" do
      session = ServerSession.new(server: @server, transport: mock)

      assert_nil session.era
      session.mark_initialized!
      assert_equal :legacy, session.era

      session.lock_era!(:legacy)
      assert_equal :legacy, session.era
      assert_raises(RuntimeError) { session.lock_era!(:modern) }
    end

    test "ServerSession accepts a preset era and validates era values" do
      session = ServerSession.new(server: @server, transport: mock, era: :modern)

      assert_equal :modern, session.era
      assert_raises(ArgumentError) { ServerSession.new(server: @server, transport: mock, era: :future) }
      assert_raises(ArgumentError) { session.lock_era!(:future) }
    end

    test "#handle initialize request returns protocol info, server info, and capabilities" do
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }

      response = @server.handle(request)
      refute_nil response

      expected_result = {
        jsonrpc: "2.0",
        id: 1,
        result: {
          protocolVersion: Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION,
          capabilities: {
            prompts: { listChanged: true },
            resources: { listChanged: true },
            tools: { listChanged: true },
            logging: {},
          },
          serverInfo: {
            description: "Test server",
            icons: [{ mimeType: "image/png", sizes: ["48x48", "96x96"], src: "https://example.com", theme: "light" }],
            name: @server_name,
            title: "Example Server Display Name",
            version: "1.2.3",
          },
          instructions: "Optional instructions for the client",
        },
      }

      assert_equal expected_result, response
      assert_instrumentation_data({ method: "initialize", client: { name: "test-client", version: "1.0.0" } })
    end

    test "#handle initialize result carries declared capability extensions" do
      server = Server.new(
        name: "extensions_test",
        capabilities: {
          tools: { listChanged: true },
          extensions: { "com.example/feature" => { enabled: true } },
        },
      )

      response = server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })

      assert_equal(
        { "com.example/feature" => { enabled: true } },
        response.dig(:result, :capabilities, :extensions),
      )
    end

    test "Server.new accepts an MCP::Server::Capabilities instance" do
      capabilities = Server::Capabilities.new
      capabilities.support_tools
      capabilities.support_extensions("io.modelcontextprotocol/tasks" => {})

      server = Server.new(name: "extensions_test", capabilities: capabilities)
      response = server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })

      assert_equal(
        {
          tools: {},
          extensions: { "io.modelcontextprotocol/tasks" => {} },
        },
        response.dig(:result, :capabilities),
      )
    end

    test "client-declared capability extensions are readable via client_capabilities" do
      extensions = { "com.example/feature": { enabled: true } }
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(capabilities: { extensions: extensions }),
      }

      @server.handle(request)

      assert_equal extensions, @server.client_capabilities[:extensions]
    end

    test "client-declared capability extensions are readable via the session" do
      session = ServerSession.new(server: @server, transport: mock)
      extensions = { "com.example/feature": {} }
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(capabilities: { extensions: extensions }),
      }

      @server.handle(request, session: session)

      assert_equal extensions, session.client_capabilities[:extensions]
    end

    test "#handle initialize request with clientInfo includes client in instrumentation data" do
      client_info = { name: "test_client", version: "1.0.0" }
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(clientInfo: client_info),
      }

      @server.handle(request)
      assert_instrumentation_data({ method: "initialize", client: client_info })
    end

    test "instrumentation data includes client info for subsequent requests after initialize" do
      client_info = { name: "test_client", version: "1.0.0" }
      initialize_request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(clientInfo: client_info),
      }
      @server.handle(initialize_request)

      ping_request = {
        jsonrpc: "2.0",
        method: "ping",
        id: 2,
      }
      @server.handle(ping_request)
      assert_instrumentation_data({ method: "ping", client: client_info })
    end

    test "#handle rejects duplicate initialize on an already-initialized session with -32600" do
      session = ServerSession.new(server: @server, transport: mock)

      first_request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(clientInfo: { name: "original", version: "1.0" }),
      }
      first_response = @server.handle(first_request, session: session)
      refute_nil first_response[:result]

      second_request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 2,
        params: initialize_params(clientInfo: { name: "intruder", version: "9.9" }, protocolVersion: "2024-11-05"),
      }
      second_response = @server.handle(second_request, session: session)

      assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, second_response[:error][:code]
      assert_equal "Invalid Request", second_response[:error][:message]
      assert_equal({ name: "original", version: "1.0" }, session.client)
    end

    test "#handle initialize with empty params returns -32602 and does not initialize the session" do
      session = ServerSession.new(server: @server, transport: mock)

      response = @server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: {} }, session: session)

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      refute_predicate session, :initialized?
    end

    test "#handle initialize without params returns -32602" do
      response = @server.handle({ jsonrpc: "2.0", method: "initialize", id: 1 })

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
    end

    test "#handle initialize with a missing required field returns -32602" do
      [:protocolVersion, :capabilities, :clientInfo].each do |field|
        params = initialize_params.tap { |hash| hash.delete(field) }

        response = @server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: params })

        assert_equal(-32602, response[:error][:code], "expected -32602 when #{field} is missing")
        assert_includes response[:error][:data], field.to_s
      end
    end

    test "#handle initialize with clientInfo missing name or version returns -32602" do
      [{ name: "client-without-version" }, { version: "1.0.0" }].each do |client_info|
        response = @server.handle({
          jsonrpc: "2.0",
          method: "initialize",
          id: 1,
          params: initialize_params(clientInfo: client_info),
        })

        assert_equal(-32602, response[:error][:code])
        assert_includes response[:error][:data], "clientInfo"
      end
    end

    test "#handle initialize with an unsupported protocolVersion still negotiates the fallback version" do
      response = @server.handle({
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(protocolVersion: "1999-01-01"),
      })

      assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, response[:result][:protocolVersion]
    end

    test "instrumentation data does not include client key when no clientInfo provided" do
      request = {
        jsonrpc: "2.0",
        method: "ping",
        id: 1,
      }

      @server.handle(request)
      assert_instrumentation_data({ method: "ping" })
    end

    test "unsupported method instrumentation includes client from session" do
      session = ServerSession.new(server: @server, transport: mock)
      session.store_client_info(client: { name: "session-client", version: "1.0" })

      request = {
        jsonrpc: "2.0",
        method: "does/not/exist",
        id: 1,
      }

      @server.handle(request, session: session)
      assert_instrumentation_data({ method: "unsupported_method", client: { name: "session-client", version: "1.0" } })
    end

    test "instrumentation of a method of an undeclared capability includes its name, the error and the client from session" do
      @server.capabilities = { tools: {} }
      session = ServerSession.new(server: @server, transport: mock)
      session.store_client_info(client: { name: "session-client", version: "1.0" })

      @server.handle({ jsonrpc: "2.0", method: "prompts/list", id: 1 }, session: session)

      assert_instrumentation_data({
        method: "prompts/list",
        error: :method_not_found,
        client: { name: "session-client", version: "1.0" },
      })
    end

    test "instrumentation of a method removed from the modern lifecycle includes its name and the error" do
      Methods::MODERN_REMOVED_METHODS.each do |method|
        session = ServerSession.new(server: @server, transport: mock, era: :modern)

        @server.handle(modern_request(method, {}), session: session)

        assert_instrumentation_data({ method: method, error: :method_not_found })
      end
    end

    test "instrumentation of a request whose id is already in flight includes the method and the error" do
      session = ServerSession.new(server: @server, transport: mock)
      session.register_in_flight(1)

      response = @server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 }, session: session)

      assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, response.dig(:error, :code)
      assert_instrumentation_data({ method: "tools/list", error: :invalid_request })
    end

    test "#handle returns nil for notification requests" do
      request = {
        jsonrpc: "2.0",
        method: "some_notification",
      }

      assert_nil @server.handle(request)
      assert_instrumentation_data({ method: "unsupported_method" })
    end

    test "#handle notifications/initialized returns nil response" do
      request = {
        jsonrpc: "2.0",
        method: "notifications/initialized",
      }

      assert_nil @server.handle(request)
      assert_instrumentation_data({ method: "notifications/initialized" })
    end

    test "#handle_json notifications/initialized returns nil response" do
      request = JSON.generate({
        jsonrpc: "2.0",
        method: "notifications/initialized",
      })

      assert_nil @server.handle_json(request)
      assert_instrumentation_data({ method: "notifications/initialized" })
    end

    test "#handle tools/list returns available tools" do
      request = {
        jsonrpc: "2.0",
        method: "tools/list",
        id: 1,
      }

      response = @server.handle(request)
      result = response[:result]
      assert_kind_of Array, result[:tools]
      assert_equal "test_tool", result[:tools][0][:name]
      assert_equal "Test tool", result[:tools][0][:title]
      assert_equal "A test tool", result[:tools][0][:description]
      assert_equal(
        { "$schema": "https://json-schema.org/draft/2020-12/schema", type: "object" }, result[:tools][0][:inputSchema]
      )
      assert_equal({ foo: "bar" }, result[:tools][0][:_meta])
      assert_instrumentation_data({ method: "tools/list" })
    end

    test "#handle_json tools/list returns available tools" do
      request = JSON.generate({
        jsonrpc: "2.0",
        method: "tools/list",
        id: 1,
      })

      response = JSON.parse(@server.handle_json(request), symbolize_names: true)
      result = response[:result]
      assert_kind_of Array, result[:tools]
      assert_equal "test_tool", result[:tools][0][:name]
      assert_equal "Test tool", result[:tools][0][:title]
      assert_equal "A test tool", result[:tools][0][:description]
      assert_equal({ foo: "bar" }, result[:tools][0][:_meta])
    end

    test "#handle tools/list emits 2020-12 $schema on inputSchema and outputSchema" do
      tool_with_output = Tool.define(
        name: "tool_with_output",
        description: "tool with output schema",
        input_schema: { properties: { msg: { type: "string" } } },
        output_schema: { properties: { result: { type: "string" } } },
      ) do
        Tool::Response.new([{ type: "text", content: "OK" }])
      end
      server = Server.new(name: "test_server", tools: [tool_with_output])

      response = server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 })
      tool = response[:result][:tools][0]

      assert_equal "https://json-schema.org/draft/2020-12/schema", tool[:inputSchema][:"$schema"]
      assert_equal "https://json-schema.org/draft/2020-12/schema", tool[:outputSchema][:"$schema"]
    end

    test "#handle_json tools/call writes MCP::Content objects as content blocks" do
      server = Server.new(name: "test_server")
      server.define_tool(name: "chart") do
        Tool::Response.new([Content::Text.new("Here is the chart:"), Content::Image.new("aW1n", "image/png")])
      end

      request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "chart" } }
      response = JSON.parse(server.handle_json(JSON.generate(request)), symbolize_names: true)

      assert_equal(
        [{ type: "text", text: "Here is the chart:" }, { type: "image", data: "aW1n", mimeType: "image/png" }],
        response.dig(:result, :content),
      )
    end

    test "#handle tools/call executes tool and returns result" do
      tool_name = "test_tool"
      tool_args = { arg: "value" }
      tool_response = Tool::Response.new([{ result: "success" }])

      if RUBY_VERSION >= "3.1"
        # Ruby 3.1+: Mocha stub preserves `method.parameters` info.
        @tool.expects(:call).with(arg: "value", server_context: is_a(ServerContext)).returns(tool_response)
      else
        # Ruby 3.0: Mocha stub changes `method.parameters`, so `accepts_server_context?` returns false.
        @tool.expects(:call).with(arg: "value").returns(tool_response)
      end

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: {
          name: tool_name,
          arguments: tool_args,
        },
        id: 1,
      }

      response = @server.handle(request)
      assert_equal tool_response.to_h, response[:result]
      assert_instrumentation_data({ method: "tools/call", tool_name: tool_name, tool_arguments: tool_args })
    end

    test "#handle_json tools/call delivers nested object arguments with symbol keys at every level" do
      received_payload = nil
      server = Server.new(name: "test_server")
      server.define_tool(
        name: "nested_args_tool",
        input_schema: { properties: { message: { type: "string" }, payload: { type: "object" } }, required: ["message"] },
      ) do |message:, payload: nil, server_context:|
        received_payload = payload
        Tool::Response.new([{ type: "text", text: "#{message} #{server_context.class}" }])
      end

      request_json = JSON.generate(
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: {
          name: "nested_args_tool",
          arguments: { message: "hi", payload: { subject: "greet", nested: { deep: "value" } } },
        },
      )

      server.handle_json(request_json)

      assert_equal({ subject: "greet", nested: { deep: "value" } }, received_payload)
      assert_equal "greet", received_payload[:subject]
      assert_nil received_payload["subject"]
    end

    test "tool receives symbol keys when called under the JSON-round-tripped argument shape" do
      received_payload = nil
      tool = Tool.define(
        name: "nested_args_tool",
        input_schema: { properties: { payload: { type: "object" } } },
      ) do |payload: nil, server_context:|
        received_payload = payload
        Tool::Response.new([{ type: "text", text: server_context.class.to_s }])
      end

      # Round-trip the arguments through JSON the way a transport does, so the tool
      # is exercised under the symbolized shape it actually receives at runtime.
      arguments = { payload: { "subject" => "greet" } }
      delivered = JSON.parse(JSON.generate(arguments), symbolize_names: true)
      tool.call(**delivered, server_context: nil)

      assert_equal({ subject: "greet" }, received_payload)
      assert_nil received_payload["subject"]
    end

    test "#handle tools/call returns tool execution error if required tool arguments are missing" do
      tool_with_required_argument = Tool.define(
        name: "test_tool",
        title: "Test tool",
        description: "A test tool",
        input_schema: { properties: { message: { type: "string" } }, required: ["message"] },
      ) do |message: nil|
        Tool::Response.new("success #{message}")
      end

      server = Server.new(
        name: "test_server",
        tools: [tool_with_required_argument],
      )

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "test_tool", arguments: {} },
        id: 1,
      }

      response = server.handle(request)

      assert_nil response[:error]
      assert(response[:result][:isError])
      assert_equal "text", response[:result][:content][0][:type]
      assert_includes response[:result][:content][0][:text], "Missing required arguments: message"
    end

    test "#handle_json tools/call executes tool and returns result" do
      tool_name = "test_tool"
      tool_args = { arg: "value" }
      tool_response = Tool::Response.new([{ result: "success" }])

      if RUBY_VERSION >= "3.1"
        # Ruby 3.1+: Mocha stub preserves `method.parameters` info.
        @tool.expects(:call).with(arg: "value", server_context: is_a(ServerContext)).returns(tool_response)
      else
        # Ruby 3.0: Mocha stub changes `method.parameters`, so `accepts_server_context?` returns false.
        @tool.expects(:call).with(arg: "value").returns(tool_response)
      end

      request = JSON.generate({
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: tool_name, arguments: tool_args },
        id: 1,
      })

      raw_response = @server.handle_json(request)
      response = JSON.parse(raw_response, symbolize_names: true) if raw_response
      assert_equal tool_response.to_h, response[:result] if response
      assert_instrumentation_data({ method: "tools/call", tool_name: tool_name, tool_arguments: { arg: "value" } })
    end

    test "#handle_json tools/call executes tool and returns result, when the tool is typed with Sorbet" do
      skip "Sorbet is not available" unless defined?(T::Sig)

      class TypedTestTool < Tool
        tool_name "test_tool"
        description "a test tool for testing"
        input_schema({ properties: { message: { type: "string" } }, required: ["message"] })

        class << self
          extend T::Sig

          sig { params(message: String, server_context: T.nilable(T.untyped)).returns(Tool::Response) }
          def call(message:, server_context: nil)
            Tool::Response.new([{ type: "text", content: "OK" }])
          end
        end
      end

      request = JSON.generate({
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "test_tool", arguments: { message: "Hello, world!" } },
        id: 1,
      })

      server = Server.new(
        name: @server_name,
        tools: [TypedTestTool],
        prompts: [@prompt],
        resources: [@resource],
        resource_templates: [@resource_template],
      )

      raw_response = server.handle_json(request)
      response = JSON.parse(raw_response, symbolize_names: true) if raw_response

      assert_equal({ content: [{ type: "text", content: "OK" }], isError: false }, response[:result])
    end

    test "#handle answers a handler that raises outside StandardError with an internal error and reports it" do
      reported = []
      configuration = Configuration.new(exception_reporter: ->(exception, _context) { reported << exception.class })
      server = Server.new(
        name: "test_server",
        tools: [Tool.define(name: "without_a_block")],
        prompts: [Class.new(Prompt) { prompt_name("without_a_template") }],
        resources: [
          Class.new(Resource) do
            uri("unimplemented://res")
            resource_name("unimplemented")
          end,
        ],
        configuration: configuration,
      )
      server.define_tool(name: "not_implemented") { |**| raise AbstractMethodError, "later" }
      server.define_tool(name: "missing_gem") { |**| raise LoadError, "cannot load such file -- missing" }
      server.define_tool(name: "too_deep") { |**| raise SystemStackError, "stack level too deep" }
      server.define_custom_method(method_name: "custom/later") { |_params| raise AbstractMethodError, "later" }
      requests = {
        { method: "tools/call", params: { name: "without_a_block" } } => [AbstractMethodError, "Internal error calling tool without_a_block"],
        { method: "tools/call", params: { name: "not_implemented" } } => [AbstractMethodError, "Internal error calling tool not_implemented"],
        { method: "tools/call", params: { name: "missing_gem" } } => [LoadError, "Internal error calling tool missing_gem"],
        { method: "tools/call", params: { name: "too_deep" } } => [SystemStackError, "Internal error calling tool too_deep"],
        { method: "prompts/get", params: { name: "without_a_template" } } => [AbstractMethodError, "Internal error handling prompts/get request"],
        { method: "resources/read", params: { uri: "unimplemented://res" } } => [AbstractMethodError, "Internal error handling resources/read request"],
        { method: "custom/later", params: {} } => [AbstractMethodError, "Internal error handling custom/later request"],
      }

      requests.each_with_index do |(request, (exception_class, data)), index|
        reported.clear

        response = server.handle({ jsonrpc: "2.0", id: index }.merge(request))

        assert_equal({ code: -32603, message: "Internal error", data: data }, response[:error], request.inspect)
        assert_equal([exception_class], reported, request.inspect)
      end
      assert_equal({}, server.handle({ jsonrpc: "2.0", id: "after", method: "ping" })[:result])
    end

    test "#handle tools/call returns protocol error in JSON-RPC format if the tool raises an uncaught exception" do
      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: {
          name: "tool_that_raises",
          arguments: { message: "test" },
        },
        id: 1,
      }

      @server.configuration.exception_reporter.expects(:call).with do |exception, server_context|
        refute_kind_of MCP::Server::RequestHandlerError, exception
        assert_equal({ request: request }, server_context)
      end

      response = @server.handle(request)

      assert_nil response[:result]
      assert_equal(-32603, response[:error][:code])
      assert_equal "Internal error", response[:error][:message]
      assert_equal "Internal error calling tool tool_that_raises", response[:error][:data]
      assert_instrumentation_data({ method: "tools/call", tool_name: "tool_that_raises", tool_arguments: { message: "test" }, error: :internal_error })
    end

    test "registers tools with the same class name in different namespaces" do
      module Foo
        class Example < Tool
        end
      end

      module Bar
        class Example < Tool
        end
      end

      error = assert_raises(MCP::ToolNotUnique) { Server.new(tools: [Foo::Example, Bar::Example]) }
      assert_equal(<<~MESSAGE, error.message)
        Tool names should be unique. Use `tool_name` to assign unique names to:
        example
      MESSAGE
    end

    test "registers tools with the same tool name" do
      module Baz
        class Example < Tool
          tool_name "foo"
        end
      end

      module Qux
        class Example < Tool
          tool_name "foo"
        end
      end

      error = assert_raises(MCP::ToolNotUnique) { Server.new(tools: [Baz::Example, Qux::Example]) }
      assert_equal(<<~MESSAGE, error.message)
        Tool names should be unique. Use `tool_name` to assign unique names to:
        foo
      MESSAGE
    end

    test "#handle_json returns protocol error in JSON-RPC format if the tool raises an uncaught exception" do
      request = JSON.generate({
        jsonrpc: "2.0",
        method: "tools/call",
        params: {
          name: "tool_that_raises",
          arguments: { message: "test" },
        },
        id: 1,
      })

      response = JSON.parse(@server.handle_json(request), symbolize_names: true)
      assert_nil response[:result]
      assert_equal(-32603, response[:error][:code])
      assert_equal "Internal error", response[:error][:message]
      assert_equal "Internal error calling tool tool_that_raises", response[:error][:data]
      assert_instrumentation_data({ method: "tools/call", tool_name: "tool_that_raises", tool_arguments: { message: "test" }, error: :internal_error })
    end

    test "#handle tools/call returns protocol error in JSON-RPC format if input_schema raises an error during validation" do
      tool = Tool.define(
        name: "tool_with_faulty_schema",
        title: "Tool with faulty schema",
        description: "A tool with a faulty schema",
        input_schema: { type: "object", properties: { message: { type: "string" } }, required: ["message"] },
      ) { Tool::Response.new("success") }

      tool.input_schema.expects(:missing_required_arguments?).raises(RuntimeError, "Unexpected schema error")

      server = Server.new(name: "test_server", tools: [tool])

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: {
          name: "tool_with_faulty_schema",
          arguments: { message: "test" },
        },
        id: 1,
      }

      response = server.handle(request)

      assert_nil response[:result]
      assert_equal(-32603, response[:error][:code])
      assert_equal "Internal error", response[:error][:message]
      assert_equal "Internal error calling tool tool_with_faulty_schema", response[:error][:data]
    end

    test "#handle tools/call returns JSON-RPC error for unknown tool" do
      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: {
          name: "unknown_tool",
          arguments: { message: "test" },
        },
        id: 1,
      }

      response = @server.handle(request)
      assert_nil response[:result]
      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "Tool not found: unknown_tool"
      assert_instrumentation_data({ method: "tools/call", tool_name: "unknown_tool", error: :invalid_params })
    end

    test "#handle tools/call returns invalid params when arguments is not an object" do
      ["text", [1], 5, false].each do |arguments|
        request = { jsonrpc: "2.0", method: "tools/call", params: { name: "test_tool", arguments: arguments }, id: 1 }

        response = @server.handle(request)
        assert_nil response[:result]
        assert_equal(-32602, response[:error][:code])
        assert_includes response[:error][:data], "Invalid arguments: expected an object"
        assert_instrumentation_data({ method: "tools/call", tool_name: "test_tool", error: :invalid_params })
      end
    end

    test "#handle tools/call answers a name that is not a string without repeating it" do
      [5, [1], { a: 1 }, nil, 10**20_000].each do |name|
        response = @server.handle({ jsonrpc: "2.0", method: "tools/call", params: { name: name, arguments: {} }, id: 1 })

        assert_equal({ code: -32602, message: "Invalid params", data: "Missing or invalid name" }, response[:error])
        refute_match(/\d{20}/, JSON.generate(response))
        assert_instrumentation_data({ method: "tools/call", error: :invalid_params })
      end
    end

    test "#handle tools/call does not ask the tools_list_handler for a name that is not a string" do
      asked = false
      server = Server.new(name: "test_server", tools: [TestTool])
      server.tools_list_handler do |_params|
        asked = true
        [TestTool]
      end

      response = server.handle({ jsonrpc: "2.0", method: "tools/call", params: { name: 5 }, id: 1 })

      assert_equal({ code: -32602, message: "Invalid params", data: "Missing or invalid name" }, response[:error])
      refute asked
    end

    test "#handle_json returns JSON-RPC error for unknown tool" do
      request = JSON.generate({
        jsonrpc: "2.0",
        method: "tools/call",
        params: {
          name: "unknown_tool",
          arguments: {},
        },
        id: 1,
      })

      response = JSON.parse(@server.handle_json(request), symbolize_names: true)
      assert_nil response[:result]
      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "Tool not found: unknown_tool"
    end

    test "#handle prompts/list returns list of prompts" do
      request = {
        jsonrpc: "2.0",
        method: "prompts/list",
        id: 1,
      }

      response = @server.handle(request)
      assert_equal({ prompts: [@prompt.to_h] }, response[:result])
      assert_instrumentation_data({ method: "prompts/list" })
    end

    test "#handle prompts/get returns templated prompt" do
      request = {
        jsonrpc: "2.0",
        method: "prompts/get",
        id: 1,
        params: {
          name: "test_prompt",
          arguments: { test_argument: "Hello, friend!" },
        },
      }

      expected_result = {
        description: "Hello, world!",
        messages: [
          { role: "user", content: { text: "Hello, world!", type: "text" } },
        ],
      }

      response = @server.handle(request)
      assert_equal(expected_result, response[:result])
      assert_instrumentation_data({ method: "prompts/get", prompt_name: "test_prompt" })
    end

    test "#handle prompts/get returns error if prompt is not found" do
      request = {
        jsonrpc: "2.0",
        method: "prompts/get",
        id: 1,
        params: {
          name: "unknown_prompt",
          arguments: {},
        },
      }

      response = @server.handle(request)
      # An unknown prompt is client input, so it maps to Invalid Params (-32602), not the
      # default Internal Error (-32603); matches the tools/call and completion/complete siblings.
      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, response.dig(:error, :code)
      assert_equal("Prompt not found unknown_prompt", response[:error][:data])
      assert_instrumentation_data({ method: "prompts/get", error: :prompt_not_found })
    end

    test "#handle prompts/get answers a name that is not a string without repeating it" do
      [5, [1], { a: 1 }, nil, 10**20_000].each do |name|
        response = @server.handle({ jsonrpc: "2.0", method: "prompts/get", id: 1, params: { name: name, arguments: {} } })

        assert_equal({ code: -32602, message: "Invalid params", data: "Missing or invalid name" }, response[:error])
        refute_match(/\d{20}/, JSON.generate(response))
        assert_instrumentation_data({ method: "prompts/get", error: :invalid_params })
      end
    end

    test "#handle prompts/get returns invalid params when arguments is not an object" do
      ["text", [1], false].each do |arguments|
        request = { jsonrpc: "2.0", method: "prompts/get", id: 1, params: { name: "test_prompt", arguments: arguments } }

        response = @server.handle(request)
        assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, response.dig(:error, :code)
        assert_includes response[:error][:data], "Invalid arguments: expected an object"
        assert_instrumentation_data({ method: "prompts/get", prompt_name: "test_prompt", error: :invalid_params })
      end
    end

    test "#handle refuses params that are not an object for the methods that read named params" do
      runs = []
      tool = Tool.define(name: "counting_tool") do |**|
        runs << :tool
        Tool::Response.new([{ type: "text", text: "ran" }])
      end
      prompt = Prompt.define(name: "counting_prompt") do |_args, **|
        runs << :prompt
        Prompt::Result.new(messages: [])
      end
      server = Server.new(name: "test_server", tools: [tool], prompts: [prompt], capabilities: { tools: {}, prompts: {}, logging: {} })
      reported = []
      server.configuration.exception_reporter = ->(error, _context) { reported << error.class }

      ["tools/call", "prompts/get", "logging/setLevel"].each do |method|
        [{ jsonrpc: "2.0", id: 1, method: method }, { jsonrpc: "2.0", id: 1, method: method, params: ["counting_tool"] }].each do |request|
          response = server.handle(request)

          assert_equal(-32602, response.dig(:error, :code), request.inspect)
          assert_equal "Invalid params", response.dig(:error, :message)
        end
      end
      assert_empty runs
      assert_equal [Server::RequestHandlerError], reported.uniq
    end

    test "#handle tools/call and prompts/get still take absent and null arguments as none" do
      tool = Tool.define(name: "no_arguments") { |**| Tool::Response.new([{ type: "text", text: "ran" }]) }
      prompt = Prompt.define(name: "no_arguments") { |args, **| Prompt::Result.new(description: args.inspect, messages: []) }
      server = Server.new(name: "test_server", tools: [tool], prompts: [prompt])

      [{ name: "no_arguments" }, { name: "no_arguments", arguments: nil }].each do |params|
        assert_equal "ran", server.handle({ jsonrpc: "2.0", id: 1, method: "tools/call", params: params }).dig(:result, :content, 0, :text)
        assert_equal({ description: "{}", messages: [] }, server.handle({ jsonrpc: "2.0", id: 1, method: "prompts/get", params: params })[:result])
      end
    end

    test "#handle completion/complete refuses a ref or an argument that is not an object" do
      prompt = Prompt.define(name: "test_prompt") { |_args, **| Prompt::Result.new(messages: []) }
      server = Server.new(name: "test_server", prompts: [prompt], capabilities: { prompts: {}, completions: {} })
      handler_called = false
      server.completion_handler do |_params|
        handler_called = true
        { completion: { values: [] } }
      end
      well_formed = { ref: { type: "ref/prompt", name: "test_prompt" }, argument: { name: "x", value: "" } }
      assert_equal [], server.handle({ jsonrpc: "2.0", id: 1, method: "completion/complete", params: well_formed }).dig(:result, :completion, :values)
      handler_called = false

      [
        { ref: "ref/prompt", argument: { name: "x", value: "" } },
        { ref: ["ref/prompt"], argument: { name: "x", value: "" } },
        { ref: { type: "ref/prompt", name: "test_prompt" }, argument: "x" },
        { ref: { type: "ref/prompt", name: "test_prompt" }, argument: ["x"] },
      ].each do |params|
        response = server.handle({ jsonrpc: "2.0", id: 1, method: "completion/complete", params: params })

        assert_equal(-32602, response.dig(:error, :code), params.inspect)
      end
      refute handler_called
    end

    test "#handle prompts/get accepts string-keyed arguments and delivers symbol keys" do
      received = nil
      prompt = Prompt.define(
        name: "greeting",
        arguments: [Prompt::Argument.new(name: "who", required: true)],
      ) do |args|
        received = args
        Prompt::Result.new(description: "Hi #{args[:who]}", messages: [])
      end
      server = Server.new(name: "test_server", prompts: [prompt])

      response = server.handle({
        jsonrpc: "2.0",
        method: "prompts/get",
        id: 1,
        params: { name: "greeting", arguments: { "who" => "Sam" } },
      })

      assert_equal({ description: "Hi Sam", messages: [] }, response[:result])
      assert_equal({ who: "Sam" }, received)
    end

    test "#handle prompts/get leaves argument keys that cannot become symbols unchanged and returns -32602" do
      invalid_key = [0xFF].pack("C").force_encoding(Encoding::UTF_8)

      [{ 1 => "Sam" }, { invalid_key => "Sam" }].each do |arguments|
        request = {
          jsonrpc: "2.0",
          method: "prompts/get",
          id: 1,
          params: { name: "test_prompt", arguments: arguments },
        }

        response = @server.handle(request)

        assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, response.dig(:error, :code), arguments.inspect
        assert_equal "Missing required arguments: test_argument", response.dig(:error, :data)
      end
    end

    test "#handle prompts/get returns error if prompt arguments are invalid" do
      request = {
        jsonrpc: "2.0",
        method: "prompts/get",
        id: 1,
        params: {
          name: "test_prompt",
          arguments: { "unknown_argument" => "Hello, friend!" },
        },
      }

      response = @server.handle(request)
      # A missing required argument is client input, so it maps to Invalid Params (-32602),
      # not the default Internal Error (-32603).
      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, response.dig(:error, :code)
      assert_equal "Missing required arguments: test_argument", response[:error][:data]
      assert_instrumentation_data({
        method: "prompts/get",
        prompt_name: "test_prompt",
        error: :missing_required_arguments,
      })
    end

    test "#handle resources/list returns a list of resources" do
      request = {
        jsonrpc: "2.0",
        method: "resources/list",
        id: 1,
      }

      response = @server.handle(request)
      assert_equal({ resources: [@resource.to_h] }, response[:result])
      assert_instrumentation_data({ method: "resources/list" })
    end

    test "#resources_list_handler replaces the served resource collection" do
      other = Resource.new(uri: "https://other.invalid", name: "other", mime_type: "text/plain")
      @server.resources_list_handler { |_params| [other] }

      response = @server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })

      assert_equal({ resources: [other.to_h] }, response[:result])
    end

    test "#resources_list_handler receives server_context when it opts in" do
      real = Resource.new(uri: "https://real.invalid", name: "real", mime_type: "text/plain")
      demo = Resource.new(uri: "https://demo.invalid", name: "demo", mime_type: "text/plain")
      @server.resources_list_handler do |_params, server_context:|
        server_context[:authenticated] ? [real] : [demo]
      end

      @server.server_context = { authenticated: false }
      anon = @server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })
      @server.server_context = { authenticated: true }
      authed = @server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })

      assert_equal({ resources: [demo.to_h] }, anon[:result])
      assert_equal({ resources: [real.to_h] }, authed[:result])
    end

    test "#resources_list_handler paginates and stamps cache hints on the returned collection" do
      first = Resource.new(uri: "https://first.invalid", name: "first", mime_type: "text/plain")
      second = Resource.new(uri: "https://second.invalid", name: "second", mime_type: "text/plain")
      server = Server.new(name: @server_name, resources: [], page_size: 1, ttl_ms: 60_000)
      server.resources_list_handler { |_params| [first, second] }

      response = server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })

      assert_equal([first.to_h], response[:result][:resources])
      assert_equal("1", response[:result][:nextCursor])
      assert_equal(60_000, response[:result][:ttlMs])
    end

    test "#resources_list_handler answers per caller, so its result is never marked for shared caches" do
      shared = Resource.new(uri: "https://shared.invalid", name: "shared", mime_type: "text/plain")
      owned = Resource.new(uri: "https://owned.invalid", name: "owned", mime_type: "text/plain")
      template = ResourceTemplate.new(uri_template: "https://shared.invalid/{path}", name: "shared_template")
      server = Server.new(
        name: @server_name,
        resources: [shared],
        resource_templates: [template],
        page_size: 1,
        ttl_ms: 60_000,
        cache_scope: "public",
      )

      # The constructor-provided resources are the same for every caller and keep the scope the server was configured with.
      assert_equal("public", server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 }).dig(:result, :cacheScope))

      server.resources_list_handler do |_params, server_context:|
        server_context[:authenticated] ? [shared, owned] : [shared]
      end
      server.server_context = { authenticated: true }

      [
        [{ jsonrpc: "2.0", method: "resources/list", id: 1 }, "shared"],
        [{ jsonrpc: "2.0", method: "resources/list", id: 2, params: { cursor: "1" } }, "owned"],
        [modern_request("resources/list", {}), "shared"],
        [modern_request("resources/list", { cursor: "1" }), "owned"],
      ].each do |request, listed|
        result = server.handle(request)[:result]

        assert_equal([listed], result[:resources].map { |resource| resource[:name] })
        assert_equal("private", result[:cacheScope], "the page listing #{listed}")
        assert_equal(60_000, result[:ttlMs])
      end

      # The handler covers the list only: the resource templates keep the scope the server was configured with.
      assert_equal("public", server.handle({ jsonrpc: "2.0", method: "resources/templates/list", id: 3 }).dig(:result, :cacheScope))
    end

    test "#resources_list_handler serves a server with no constructor-provided resources" do
      only = Resource.new(uri: "https://only.invalid", name: "only", mime_type: "text/plain")
      server = Server.new(name: @server_name, resources: [])
      server.resources_list_handler { |_params| [only] }

      response = server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })

      assert_equal({ resources: [only.to_h] }, response[:result])
    end

    test "#handle resources/read returns an empty array of contents by default" do
      request = {
        jsonrpc: "2.0",
        method: "resources/read",
        id: 1,
        params: {
          uri: "https://test_resource.invalid",
        },
      }

      response = @server.handle(request)
      assert_equal({ contents: [] }, response[:result])
      assert_instrumentation_data({ method: "resources/read", resource_uri: "https://test_resource.invalid" })
    end

    test "#resources_read_handler contents are written like the contents of a class-based resource" do
      item = { uri: "x://a", mimeType: "text/plain", text: "hello" }
      text = -> { Resource::TextContents.new(uri: "x://a", mime_type: "text/plain", text: "hello") }
      blob = Resource::BlobContents.new(uri: "x://a", mime_type: "image/png", data: "aGk=")
      {
        [text.call] => [item],
        text.call => [item],
        [item] => [item],
        item => [item],
        [text.call, item, blob] => [item, item, blob.to_h],
        { contents: [text.call], ttlMs: 5 } => [item],
        { "contents" => text.call } => [item],
        [] => [],
      }.each do |returned, contents|
        by_handler = Server.new(name: "test", resources: [Resource.new(uri: "x://a", name: "a")])
        by_handler.resources_read_handler { |_params| returned }

        response = by_handler.handle({ jsonrpc: "2.0", id: 1, method: "resources/read", params: { uri: "x://a" } })

        assert_equal(contents, response.dig(:result, :contents), returned.inspect)
        next if returned.is_a?(Hash) && returned.key?(:ttlMs)

        # The same value from a class-based resource, where the server always wrote it this way.
        by_class = Server.new(name: "test", resources: [Resource.define(uri: "x://a", name: "a") { returned.is_a?(Hash) && (returned[:contents] || returned["contents"]) || returned }])
        class_response = by_class.handle({ jsonrpc: "2.0", id: 1, method: "resources/read", params: { uri: "x://a" } })
        assert_equal(class_response.dig(:result, :contents), response.dig(:result, :contents), returned.inspect) unless returned == []
      end
    end

    test "#resources_read_handler sets the resources/read handler" do
      @server.resources_read_handler do |request|
        {
          uri: request[:uri],
          mimeType: "text/plain",
          text: "Lorem ipsum dolor sit amet",
        }
      end

      request = {
        jsonrpc: "2.0",
        method: "resources/read",
        id: 1,
        params: {
          uri: "https://test_resource.invalid/my_resource",
        },
      }

      response = @server.handle(request)
      assert_equal(
        { contents: [{ uri: "https://test_resource.invalid/my_resource", mimeType: "text/plain", text: "Lorem ipsum dolor sit amet" }] },
        response[:result],
      )
    end

    test "#handle resources/read returns -32602 with the uri in error data when the handler raises ResourceNotFoundError" do
      # Per SEP-2164, resource-not-found errors use the standard JSON-RPC Invalid Params code (-32602)
      # and carry the requested URI in `data`.
      @server.resources_read_handler do |request|
        raise Server::ResourceNotFoundError.new(request[:uri], request)
      end

      response = @server.handle({
        jsonrpc: "2.0",
        method: "resources/read",
        id: 1,
        params: { uri: "file:///missing.txt" },
      })

      assert_equal(-32602, response[:error][:code])
      assert_equal("Resource not found: file:///missing.txt", response[:error][:message])
      assert_equal({ uri: "file:///missing.txt" }, response[:error][:data])
    end

    test "#handle resources/templates/list returns a list of resource templates" do
      request = {
        jsonrpc: "2.0",
        method: "resources/templates/list",
        id: 1,
      }

      response = @server.handle(request)
      assert_equal(
        {
          resourceTemplates: [@resource_template.to_h],
        },
        response[:result],
      )
      assert_instrumentation_data({ method: "resources/templates/list" })
    end

    class GreetingResource < Resource
      uri "greeting://hello"
      resource_name "greeting"
      mime_type "text/plain"

      class << self
        def contents
          [Resource::TextContents.new(uri: uri, mime_type: mime_type, text: "hello")]
        end
      end
    end

    class UserProfileTemplate < ResourceTemplate
      uri_template "users://{user_id}/profile"
      resource_template_name "user_profile"
      mime_type "text/plain"

      class << self
        def contents(user_id:)
          [Resource::TextContents.new(uri: "users://#{user_id}/profile", mime_type: mime_type, text: "profile of #{user_id}")]
        end
      end
    end

    def read_resource_request(uri)
      {
        jsonrpc: "2.0",
        method: "resources/read",
        id: 1,
        params: { uri: uri },
      }
    end

    test "#handle resources/read auto-routes to a class-based resource by exact URI" do
      configuration = MCP::Configuration.new
      configuration.instrumentation_callback = instrumentation_helper.callback
      server = Server.new(name: "test_server", resources: [GreetingResource], configuration: configuration)

      response = server.handle(read_resource_request("greeting://hello"))

      expected = [{ uri: "greeting://hello", mimeType: "text/plain", text: "hello" }]
      assert_equal({ contents: expected }, response[:result])
      assert_instrumentation_data({ method: "resources/read", resource_uri: "greeting://hello" })
    end

    test "#handle resources/read wraps a single contents object returned by a class-based resource" do
      resource = Resource.define(uri: "single://one", name: "single") do
        Resource::TextContents.new(uri: "single://one", mime_type: "text/plain", text: "only one")
      end
      server = Server.new(name: "test_server", resources: [resource])

      response = server.handle(read_resource_request("single://one"))

      expected = [{ uri: "single://one", mimeType: "text/plain", text: "only one" }]
      assert_equal({ contents: expected }, response[:result])
    end

    test "#handle resources/read passes server_context to contents that opt in" do
      received = nil
      resource = Resource.define(uri: "ctx://resource", name: "ctx") do |server_context:|
        received = server_context
        [Resource::TextContents.new(uri: "ctx://resource", mime_type: "text/plain", text: "ctx")]
      end
      server = Server.new(name: "test_server", resources: [resource])

      server.handle(read_resource_request("ctx://resource"))

      assert_instance_of ServerContext, received
    end

    test "#handle resources/read auto-routes to a class-based resource template with extracted params" do
      configuration = MCP::Configuration.new
      configuration.instrumentation_callback = instrumentation_helper.callback
      server = Server.new(name: "test_server", resource_templates: [UserProfileTemplate], configuration: configuration)

      response = server.handle(read_resource_request("users://42/profile"))

      expected = [{ uri: "users://42/profile", mimeType: "text/plain", text: "profile of 42" }]
      assert_equal({ contents: expected }, response[:result])
      assert_instrumentation_data({
        method: "resources/read",
        resource_uri: "users://42/profile",
        resource_template: "users://{user_id}/profile",
      })
    end

    test "#handle resources/read prefers an exact resource match over a template match" do
      resource = Resource.define(uri: "users://42/profile", name: "pinned_profile") do
        [Resource::TextContents.new(uri: "users://42/profile", mime_type: "text/plain", text: "pinned")]
      end
      server = Server.new(name: "test_server", resources: [resource], resource_templates: [UserProfileTemplate])

      response = server.handle(read_resource_request("users://42/profile"))

      assert_equal "pinned", response[:result][:contents].first[:text]
    end

    test "#handle resources/read returns -32602 for an unknown URI when class-based resources are registered" do
      server = Server.new(name: "test_server", resources: [GreetingResource])

      response = server.handle(read_resource_request("greeting://unknown"))

      assert_equal(-32602, response[:error][:code])
      assert_equal("Resource not found: greeting://unknown", response[:error][:message])
      assert_equal({ uri: "greeting://unknown" }, response[:error][:data])
    end

    test "#handle resources/read returns -32602 for a non-matching URI when class-based templates are registered" do
      server = Server.new(name: "test_server", resource_templates: [UserProfileTemplate])

      response = server.handle(read_resource_request("users://42/settings"))

      assert_equal(-32602, response[:error][:code])
      assert_equal({ uri: "users://42/settings" }, response[:error][:data])
    end

    test "#handle resources/read keeps returning [] for unknown URIs when only instance-based resources are registered" do
      server = Server.new(name: "test_server", resources: [@resource], resource_templates: [@resource_template])

      response = server.handle(read_resource_request("unknown://resource"))

      assert_equal({ contents: [] }, response[:result])
    end

    test "#resources_read_handler overrides auto-routing for class-based resources" do
      server = Server.new(name: "test_server", resources: [GreetingResource])
      server.resources_read_handler do |request|
        [{ uri: request[:uri], mimeType: "text/plain", text: "handler wins" }]
      end

      response = server.handle(read_resource_request("greeting://hello"))

      assert_equal "handler wins", response[:result][:contents].first[:text]
    end

    test "#handle resources/read without uri returns -32602" do
      response = @server.handle({ jsonrpc: "2.0", method: "resources/read", id: 1, params: {} })

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "uri"
    end

    test "#handle resources/read without params returns -32602" do
      response = @server.handle({ jsonrpc: "2.0", method: "resources/read", id: 1 })

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
    end

    test "#handle resources/read with a non-string uri returns -32602 when class-based resources are registered" do
      server = Server.new(name: "test_server", resources: [GreetingResource])

      response = server.handle(read_resource_request(123))

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "uri"
    end

    test "#handle resources/read without uri does not invoke a custom handler" do
      handler_called = false
      @server.resources_read_handler do |_request|
        handler_called = true
        []
      end

      response = @server.handle({ jsonrpc: "2.0", method: "resources/read", id: 1, params: {} })

      assert_equal(-32602, response[:error][:code])
      refute handler_called
    end

    test "#handle resources/read with a non-string uri returns -32602 when class-based templates are registered" do
      server = Server.new(name: "test_server", resource_templates: [UserProfileTemplate])

      response = server.handle(read_resource_request(123))

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "uri"
    end

    test "#handle resources/read with params that are not an object returns -32602" do
      response = @server.handle({ jsonrpc: "2.0", method: "resources/read", id: 1, params: [] })

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
    end

    test "#handle resources/read with a null uri returns -32602 when class-based templates are registered" do
      server = Server.new(name: "test_server", resource_templates: [UserProfileTemplate])

      response = server.handle(read_resource_request(nil))

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "uri"
    end

    test "#handle resources/read with a non-string uri does not invoke a custom handler" do
      handler_called = false
      @server.resources_read_handler do |_request|
        handler_called = true
        []
      end

      response = @server.handle(read_resource_request(123))

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      refute handler_called
    end

    test "#handle resources/read without uri returns -32602 for a modern request" do
      handler_called = false
      @server.resources_read_handler do |_request|
        handler_called = true
        []
      end

      response = @server.handle(modern_request("resources/read", {}))

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "uri"
      refute handler_called
    end

    test "#handle resources/list and resources/templates/list render class-based and instance-based entries together" do
      server = Server.new(
        name: "test_server",
        resources: [@resource, GreetingResource],
        resource_templates: [@resource_template, UserProfileTemplate],
      )

      list_response = server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })
      assert_equal [@resource.to_h, GreetingResource.to_h], list_response[:result][:resources]

      templates_response = server.handle({ jsonrpc: "2.0", method: "resources/templates/list", id: 1 })
      assert_equal [@resource_template.to_h, UserProfileTemplate.to_h], templates_response[:result][:resourceTemplates]
    end

    test "#resources= rebuilds the resource index used for auto-routing" do
      server = Server.new(name: "test_server", resources: [GreetingResource])

      replacement = Resource.define(uri: "replacement://res", name: "replacement") do
        [Resource::TextContents.new(uri: "replacement://res", mime_type: "text/plain", text: "replaced")]
      end
      server.resources = [replacement]

      response = server.handle(read_resource_request("replacement://res"))
      assert_equal "replaced", response[:result][:contents].first[:text]

      stale_response = server.handle(read_resource_request("greeting://hello"))
      assert_equal(-32602, stale_response[:error][:code])
    end

    test "#initialize rejects a tool without a name" do
      tool = Tool.define { Tool::Response.new([]) }

      error = assert_raises(ArgumentError) { Server.new(name: "test_server", tools: [tool]) }
      assert_equal("A tool must have a name to be registered. Pass `name:` or use `tool_name` to assign one.", error.message)
    end

    test "#initialize rejects several tools without a name instead of keeping only the last" do
      tools = Array.new(2) { Tool.define { Tool::Response.new([]) } }

      assert_raises(ArgumentError) { Server.new(name: "test_server", tools: tools) }
    end

    NamedByItsConstantTool = Tool.define { Tool::Response.new([]) }

    test "#initialize accepts a tool named by the constant it was assigned to" do
      server = Server.new(name: "test_server", tools: [NamedByItsConstantTool])

      assert_equal({ "named_by_its_constant_tool" => NamedByItsConstantTool }, server.tools)
    end

    test "#tools= rejects a tool without a name and keeps the previous tools" do
      server = Server.new(name: "test_server", tools: [@tool_with_no_args])
      tool = Tool.define { Tool::Response.new([]) }

      assert_raises(ArgumentError) { server.tools = [tool] }
      assert_raises(ArgumentError) { server.tools = { "ignored_key" => tool } }
      assert_equal({ "tool_with_no_args" => @tool_with_no_args }, server.tools)
    end

    test "#define_tool rejects a tool without a name before registering it" do
      server = Server.new(name: "test_server", tools: [@tool_with_no_args])

      assert_raises(ArgumentError) { server.define_tool { Tool::Response.new([]) } }
      assert_equal({ "tool_with_no_args" => @tool_with_no_args }, server.tools)
    end

    test "#tools= replaces the tools that tools/call dispatches to" do
      server = Server.new(name: "test_server", tools: [@tool])
      replacement = Tool.define(name: "replacement") { Tool::Response.new([{ type: "text", text: "replaced" }]) }

      server.tools = [replacement]

      response = server.handle({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "replacement" } })
      assert_equal "replaced", response.dig(:result, :content, 0, :text)
      assert_equal ["replacement"], server.tools.keys
    end

    test "#tools= accepts the Hash #tools returns" do
      server = Server.new(name: "test_server", tools: [@tool])

      server.tools = server.tools.merge("ignored_key" => @tool_with_no_args)

      assert_equal({ "test_tool" => @tool, "tool_with_no_args" => @tool_with_no_args }, server.tools)
    end

    test "#tools= refuses duplicate names and keeps the previous tools" do
      server = Server.new(name: "test_server", tools: [@tool])

      assert_raises(ToolNotUnique) { server.tools = [@tool_with_no_args, @tool_with_no_args] }
      assert_equal ["test_tool"], server.tools.keys
    end

    test "#prompts= replaces the prompts that prompts/get serves" do
      server = Server.new(name: "test_server")

      server.prompts = [@prompt]

      response = server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "prompts/get",
        params: { name: "test_prompt", arguments: { test_argument: "x" } },
      })
      assert_equal "Hello, world!", response.dig(:result, :description)
    end

    test "#prompts= refuses a prompt the protocol version does not support and keeps the previous prompts" do
      configuration = Configuration.new(protocol_version: "2025-03-26")
      server = Server.new(name: "test_server", configuration: configuration)

      assert_raises(ArgumentError) { server.prompts = [@prompt] }
      assert_empty server.prompts
    end

    test "#initialize rejects a prompt without a name" do
      prompt = Prompt.define(description: "Greets the user") {}

      error = assert_raises(ArgumentError) { Server.new(name: "test_server", prompts: [prompt]) }
      assert_equal("A prompt must have a name to be registered. Pass `name:` or use `prompt_name` to assign one.", error.message)
    end

    test "#initialize rejects several prompts without a name instead of keeping only the last" do
      prompts = Array.new(2) { Prompt.define(description: "Greets the user") {} }

      assert_raises(ArgumentError) { Server.new(name: "test_server", prompts: prompts) }
    end

    NamedByItsConstantPrompt = Prompt.define(description: "Greets the user") {}

    test "#initialize accepts a prompt named by the constant it was assigned to" do
      server = Server.new(name: "test_server", prompts: [NamedByItsConstantPrompt])

      assert_equal({ "named_by_its_constant_prompt" => NamedByItsConstantPrompt }, server.prompts)
    end

    test "#prompts= rejects a prompt without a name and keeps the previous prompts" do
      server = Server.new(name: "test_server", prompts: [@prompt])
      prompt = Prompt.define(description: "Greets the user") {}

      assert_raises(ArgumentError) { server.prompts = [prompt] }
      assert_raises(ArgumentError) { server.prompts = { "ignored_key" => prompt } }
      assert_equal({ "test_prompt" => @prompt }, server.prompts)
    end

    test "#define_prompt rejects a prompt without a name before registering it" do
      server = Server.new(name: "test_server", prompts: [@prompt])

      assert_raises(ArgumentError) { server.define_prompt(description: "Greets the user") {} }
      assert_equal({ "test_prompt" => @prompt }, server.prompts)
    end

    test "#define_prompt keeps the registered prompt when its replacement is refused" do
      server = Server.new(name: "test_server", configuration: Configuration.new(protocol_version: "2025-03-26"))

      assert_nil server.define_prompt(name: "greet") {}
      registered = server.prompts["greet"]

      assert_raises(ArgumentError) { server.define_prompt(name: "greet", title: "Greet") {} }
      assert_same registered, server.prompts["greet"]
    end

    test "#define_resource registers a resource served by auto-routing" do
      server = Server.new(name: "test_server")
      server.define_resource(uri: "defined://res", name: "defined", mime_type: "text/plain") do
        [Resource::TextContents.new(uri: "defined://res", mime_type: "text/plain", text: "defined body")]
      end

      list_response = server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })
      assert_equal ["defined"], list_response[:result][:resources].map { |resource| resource[:name] }

      response = server.handle(read_resource_request("defined://res"))
      assert_equal "defined body", response[:result][:contents].first[:text]
    end

    test "#define_resource and #define_resource_template leave the lists given to the constructor unchanged" do
      resources = [Resource.new(uri: "shared://res", name: "shared")].freeze
      templates = [ResourceTemplate.new(uri_template: "shared://{id}", name: "shared")].freeze
      servers = ["first", "second"].map do |name|
        server = Server.new(name: name, resources: resources, resource_templates: templates)
        server.define_resource(uri: "own://#{name}", name: name) { "text" }
        server.define_resource_template(uri_template: "own://#{name}/{id}", name: name) { |id:| id }
        server
      end

      assert_equal(["shared://res", "own://first"], servers[0].resources.map(&:uri))
      assert_equal(["shared://res", "own://second"], servers[1].resources.map(&:uri))
      assert_equal(["shared://{id}", "own://first/{id}"], servers[0].resource_templates.map(&:uri_template))
      assert_equal(["shared://{id}", "own://second/{id}"], servers[1].resource_templates.map(&:uri_template))
    end

    test "#define_resource and #define_resource_template leave assigned lists unchanged" do
      resources = [Resource.new(uri: "assigned://res", name: "assigned")]
      templates = [ResourceTemplate.new(uri_template: "assigned://{id}", name: "assigned")]
      server = Server.new(name: "assigned")
      server.resources = resources
      server.resource_templates = templates
      server.define_resource(uri: "own://res", name: "own") { "text" }
      server.define_resource_template(uri_template: "own://{id}", name: "own") { |id:| id }

      assert_equal(["assigned://res"], resources.map(&:uri))
      assert_equal(["assigned://{id}"], templates.map(&:uri_template))
      assert_equal(["assigned://res", "own://res"], server.resources.map(&:uri))
    end

    test "#define_resource_template registers a template served by auto-routing" do
      server = Server.new(name: "test_server")
      server.define_resource_template(uri_template: "items://{item_id}", name: "item_template") do |item_id:|
        [Resource::TextContents.new(uri: "items://#{item_id}", mime_type: "text/plain", text: "item #{item_id}")]
      end

      templates_response = server.handle({ jsonrpc: "2.0", method: "resources/templates/list", id: 1 })
      assert_equal ["item_template"], templates_response[:result][:resourceTemplates].map { |template| template[:name] }

      response = server.handle(read_resource_request("items://7"))
      assert_equal "item 7", response[:result][:contents].first[:text]
    end

    test "serves the methods of capabilities declared with String keys" do
      capabilities = JSON.parse('{"tools":{},"prompts":{},"resources":{"subscribe":true},"logging":{}}')
      server = Server.new(name: "test_server", tools: [@tool_with_no_args], capabilities: capabilities)

      response = server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      assert_equal capabilities, response.dig(:result, :capabilities)

      {
        "tools/list" => {},
        "tools/call" => { name: "tool_with_no_args", arguments: {} },
        "prompts/list" => {},
        "resources/list" => {},
        "resources/subscribe" => { uri: "https://test_resource.invalid" },
        "logging/setLevel" => { level: "info" },
      }.each do |method, params|
        response = server.handle({ jsonrpc: "2.0", method: method, id: 2, params: params })
        assert_nil response[:error], "#{method} is refused although its capability is declared"
      end
    end

    test "#configure_logging_level returns empty hash on success" do
      response = @server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "logging/setLevel",
          params: {
            level: "info",
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert_equal({}, response[:result])
      refute response.key?(:error)
    end

    test "#configure_logging_level does not warn after a modern initialize request is counter-offered" do
      # `initialize` asking for 2026-07-28 lands on 2025-11-25, where logging is not deprecated,
      # so no warning fires. On the modern lifecycle itself `logging/setLevel` is a removed method
      # and never reaches this handler.
      server = Server.new(tools: [TestTool])
      server.handle(
        {
          jsonrpc: "2.0",
          method: "initialize",
          id: 1,
          params: {
            protocolVersion: "2026-07-28",
            capabilities: {},
            clientInfo: { name: "test-client", version: "1.0" },
          },
        },
      )

      response = nil
      assert_no_deprecation_warning do
        response = server.handle(
          {
            jsonrpc: "2.0",
            id: 2,
            method: "logging/setLevel",
            params: {
              level: "info",
            },
          },
        )
      end

      assert_empty response[:result]
    end

    test "#configure_logging_level does not warn when negotiated protocol version is older" do
      server = Server.new(tools: [TestTool])
      server.handle(
        {
          jsonrpc: "2.0",
          method: "initialize",
          id: 1,
          params: {
            protocolVersion: "2025-11-25",
            capabilities: {},
            clientInfo: { name: "test-client", version: "1.0" },
          },
        },
      )

      assert_no_deprecation_warning do
        server.handle(
          {
            jsonrpc: "2.0",
            id: 2,
            method: "logging/setLevel",
            params: {
              level: "info",
            },
          },
        )
      end
    end

    test "#configure_logging_level returns an error object when invalid log level is provided" do
      server = Server.new(
        tools: [TestTool],
        configuration: Configuration.new(validate_tool_call_arguments: true),
      )

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "logging/setLevel",
          params: {
            level: "invalid_level",
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert_equal(-32602, response[:error][:code])
      assert_includes response[:error][:data], "Invalid log level invalid_level"
    end

    test "#configure_logging_level answers a level that is not a string without repeating it" do
      [5, [1], { a: 1 }, nil, 10**20_000].each do |level|
        response = @server.handle({ jsonrpc: "2.0", id: 1, method: "logging/setLevel", params: { level: level } })

        assert_equal({ code: -32602, message: "Invalid params", data: "Missing or invalid level" }, response[:error])
        refute_match(/\d{20}/, JSON.generate(response))
      end
    end

    test "#configure_logging_level returns an error object when server has not logging capability" do
      server = Server.new(
        tools: [TestTool],
        configuration: Configuration.new(validate_tool_call_arguments: true),
        capabilities: {
          tools: { listChanged: true },
          prompts: { listChanged: true },
          resources: { listChanged: true },
        },
      )

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "logging/setLevel",
          params: {
            level: "debug",
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert_equal(-32601, response[:error][:code])
      assert_equal "Method not found", response[:error][:message]
      assert_includes response[:error][:data], "Server does not support logging"
    end

    test "#handle method with missing required top-level capability returns Method not found" do
      # A method of an undeclared capability is one the server does not implement, as the TypeScript and Python
      # servers answer for a handler they never registered; -32603 would read as a crash.
      @server.capabilities = {}

      response = @server.handle({ jsonrpc: "2.0", method: "prompts/list", id: 1 })
      assert_equal(-32601, response[:error][:code])
      assert_equal "Method not found", response[:error][:message]
      assert_equal "Server does not support prompts (required for prompts/list)", response[:error][:data]

      response = @server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })
      assert_equal(-32601, response[:error][:code])
      assert_equal "Method not found", response[:error][:message]
      assert_equal "Server does not support resources (required for resources/list)", response[:error][:data]
    end

    test "#handle method with missing required nested capability returns Method not found" do
      @server.capabilities = { resources: {} }
      response = @server.handle({ jsonrpc: "2.0", method: "resources/subscribe", id: 1 })
      assert_equal(-32601, response[:error][:code])
      assert_equal "Method not found", response[:error][:message]
      assert_equal "Server does not support resources.subscribe (required for resources/subscribe)",
        response[:error][:data]
    end

    test "#handle unknown method returns method not found error" do
      request = {
        jsonrpc: "2.0",
        id: 1,
        method: "unknown_method",
      }

      response = @server.handle(request)

      assert_equal "Method not found", response[:error][:message]
      assert_equal "unknown_method", response[:error][:data]
      assert_instrumentation_data({ method: "unsupported_method" })
    end

    test "#handle refuses a request whose id is null without running it" do
      calls = 0
      @server.define_tool(name: "count") do
        calls += 1
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      response = @server.handle({ jsonrpc: "2.0", id: nil, method: "tools/call", params: { name: "count", arguments: {} } })

      assert_equal({ jsonrpc: "2.0", error: { code: -32600, message: "Invalid Request", data: "Request ID must not be null" } }, response)
      assert_equal 0, calls
    end

    test "#handle does not run a protocol request method sent without an id" do
      # Framed as a notification, the message could never be answered; the TypeScript and Python servers drop it too.
      calls = 0
      @server.define_tool(name: "count") do
        calls += 1
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      assert_nil @server.handle({ jsonrpc: "2.0", method: "tools/call", params: { name: "count", arguments: {} } })
      assert_nil @server.handle({ jsonrpc: "2.0", method: "tools/list" })
      assert_equal 0, calls
    end

    test "#handle still runs a custom method sent without an id" do
      # `define_custom_method` serves notifications as well as requests, so only the protocol's own request methods need an id.
      seen = []
      @server.define_custom_method(method_name: "notify") { |params| seen << params[:event] }

      assert_nil @server.handle({ jsonrpc: "2.0", method: "notify", params: { event: "custom" } })

      assert_equal ["custom"], seen
    end

    test "#handle accepts any string as the request id and echoes it" do
      # MCP, like JSON-RPC 2.0, allows any string or integer id; the TypeScript and Python servers accept these.
      ["req.1", "call:42", "urn:uuid:6f1c4e0a-2b7d-4c1e-9a3f-0d2c8b1e5f77", "request 123", "<script>alert('x')</script>", ""].each do |id|
        response = @server.handle({ jsonrpc: "2.0", id: id, method: "ping" })

        assert_equal({ jsonrpc: "2.0", id: id, result: {} }, response, id.inspect)
      end
    end

    test "#handle_json keeps a request id with a newline on one line of the response" do
      json = @server.handle_json({ jsonrpc: "2.0", id: "line1\nline2", method: "ping" }.to_json)

      refute_includes json, "\n"
      assert_equal "line1\nline2", JSON.parse(json)["id"]
    end

    test "#handle echoes a string request id on an error response" do
      response = @server.handle({ jsonrpc: "2.0", id: "req.1", method: "unsupported_method" })

      assert_equal "req.1", response[:id]
      assert_equal(-32601, response[:error][:code])
    end

    test "#handle still refuses a request id that is neither a string nor an integer" do
      [3.14, true, false, { a: 1 }, [1]].each do |id|
        response = @server.handle({ jsonrpc: "2.0", id: id, method: "ping" })

        refute response.key?(:id), id.inspect
        assert_equal(-32600, response[:error][:code], id.inspect)
      end
    end

    test "#handle refuses a request id that is not valid UTF-8 without running the method" do
      # Such an id cannot be written into the response; refused up front, the write it asks for does not run.
      calls = 0
      @server.define_tool(name: "count") do
        calls += 1
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      response = @server.handle({
        jsonrpc: "2.0",
        id: [0xFF].pack("C").force_encoding(Encoding::UTF_8),
        method: "tools/call",
        params: { name: "count", arguments: {} },
      })

      assert_nil response[:id]
      assert_equal(-32600, response[:error][:code])
      assert_equal 0, calls
    end

    test "#handle handles custom methods" do
      @server.define_custom_method(method_name: "add") do |params|
        params[:a] + params[:b]
      end

      request = {
        jsonrpc: "2.0",
        id: 1,
        method: "add",
        params: { a: 1, b: 2 },
      }

      response = @server.handle(request)
      assert_equal 3, response[:result]
      assert_instrumentation_data({ method: "add" })
    end

    test "#handle handles custom notifications" do
      @server.define_custom_method(method_name: "notify") do
        nil
      end

      request = {
        jsonrpc: "2.0",
        method: "notify",
      }

      response = @server.handle(request)
      assert_nil response
      assert_instrumentation_data({ method: "notify" })
    end

    test "#handle tools/call invokes around_request with correct data" do
      call_log = []
      data_before = nil
      data_after = nil

      configuration = MCP::Configuration.new
      configuration.instrumentation_callback = instrumentation_helper.callback
      configuration.around_request = ->(data, &request_handler) {
        data_before = data.dup
        call_log << :before
        request_handler.call
        call_log << :after
        data_after = data.dup
      }

      tool = Tool.define(name: "around_test_tool", description: "Test") do |arg:|
        Tool::Response.new([{ type: "text", text: arg }])
      end

      server = Server.new(name: "test_server", tools: [tool], configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "around_test_tool", arguments: { arg: "hello" } },
        id: 1,
      }

      server.handle(request)

      assert_equal([:before, :after], call_log)
      assert_equal("tools/call", data_before[:method])
      assert_nil(data_before[:tool_name])
      assert_equal("around_test_tool", data_after[:tool_name])
      assert_equal({ arg: "hello" }, data_after[:tool_arguments])
    end

    test "#handle around_request and instrumentation_callback coexist" do
      around_called = false
      callback_data = nil

      configuration = MCP::Configuration.new
      configuration.around_request = ->(_data, &request_handler) {
        around_called = true
        request_handler.call
      }
      configuration.instrumentation_callback = ->(data) {
        callback_data = data.dup
      }

      server = Server.new(name: "test_server", configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "ping",
        id: 1,
      }

      server.handle(request)

      assert(around_called)
      assert_equal("ping", callback_data[:method])
      assert(callback_data[:duration])
    end

    test "#handle reports exception and sets error when around_request raises" do
      reported_exception = nil
      reported_context = nil
      callback_data = nil

      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, server_context) {
        reported_exception = e
        reported_context = server_context
      }
      configuration.instrumentation_callback = ->(data) { callback_data = data.dup }
      configuration.around_request = ->(_data, &_request_handler) { raise "around_request failure" }

      server = Server.new(name: "test_server", configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "ping",
        id: 1,
      }

      response = server.handle(request)

      assert_equal("around_request failure", reported_exception.message)
      assert_equal({ request: request }, reported_context)
      assert_equal(:internal_error, callback_data[:error])
      assert_equal(JsonRpcHandler::ErrorCode::INTERNAL_ERROR, response[:error][:code])
    end

    test "#handle does not double-report exception_reporter when a tool handler raises" do
      report_count = 0
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(_e, _server_context) { report_count += 1 }

      failing_tool = Tool.define(name: "failing_tool", description: "Always fails") do
        raise "tool failure"
      end

      server = Server.new(name: "test_server", tools: [failing_tool], configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "failing_tool", arguments: {} },
        id: 1,
      }

      server.handle(request)

      assert_equal(1, report_count)
    end

    test "#handle reports both exceptions when around_request ensure raises after tool failure" do
      reported = []
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, _server_context) { reported << e.message }
      configuration.around_request = ->(_data, &request_handler) do
        request_handler.call
      ensure
        raise "around ensure boom"
      end

      failing_tool = Tool.define(name: "failing_tool", description: "Always fails") do
        raise "tool failure"
      end

      server = Server.new(name: "test_server", tools: [failing_tool], configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "failing_tool", arguments: {} },
        id: 1,
      }

      response = server.handle(request)

      assert_equal(["tool failure", "around ensure boom"], reported)
      assert_equal(JsonRpcHandler::ErrorCode::INTERNAL_ERROR, response[:error][:code])
      assert_nil(response[:error][:data])
    end

    test "#handle reports the same exception object reused across requests on every call" do
      reported = []
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, _server_context) { reported << e }

      shared_error = RuntimeError.new("reused")
      shared_tool = Tool.define(name: "shared_failing_tool", description: "Always fails") do
        raise shared_error
      end

      server = Server.new(name: "test_server", tools: [shared_tool], configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "shared_failing_tool", arguments: {} },
        id: 1,
      }

      server.handle(request)
      server.handle(request)

      assert_equal(2, reported.size)
      assert_same(shared_error, reported[0])
      assert_same(shared_error, reported[1])
    end

    test "#handle reports frozen exceptions raised by tool handlers without wrapping them" do
      reported = []
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, _server_context) { reported << e }

      frozen_error = RuntimeError.new("frozen failure").freeze
      frozen_tool = Tool.define(name: "frozen_tool", description: "Raises frozen") do
        raise frozen_error
      end

      server = Server.new(name: "test_server", tools: [frozen_tool], configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "frozen_tool", arguments: {} },
        id: 1,
      }

      response = server.handle(request)

      assert_equal([frozen_error], reported)
      assert_equal("Internal error calling tool frozen_tool", response[:error][:data])
    end

    test "#handle still reports via exception_reporter when around_request swallows the tool failure" do
      reported = []
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, _server_context) { reported << e.message }
      configuration.around_request = ->(_data, &request_handler) do
        request_handler.call
      rescue StandardError
        { swallowed: true }
      end

      failing_tool = Tool.define(name: "failing_tool", description: "Always fails") do
        raise "tool failure"
      end

      server = Server.new(name: "test_server", tools: [failing_tool], configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "failing_tool", arguments: {} },
        id: 1,
      }

      response = server.handle(request)

      assert_equal(["tool failure"], reported)
      assert_equal({ swallowed: true }, response[:result])
    end

    {
      "calls its block" => ->(&request_handler) { request_handler.call },
      "never calls its block" => ->(&_request_handler) { { skipped: true } },
      "swallows the error" => ->(&request_handler) do
        request_handler.call
      rescue StandardError
        { swallowed: true }
      end,
      "raises" => ->(&_request_handler) { raise "around_request failure" },
    }.each do |behavior, hook|
      test "#handle refuses a method the server does not serve when around_request #{behavior}" do
        around = []
        completed = []
        reported = []
        handled = []
        configuration = MCP::Configuration.new
        configuration.exception_reporter = ->(e, _server_context) { reported << e.message }
        configuration.instrumentation_callback = ->(data) { completed << data[:method] }
        configuration.around_request = ->(data, &request_handler) do
          around << data[:method]
          hook.call(&request_handler)
        end

        server = Server.new(name: "test_server", capabilities: { resources: { subscribe: true } }, configuration: configuration)
        server.completion_handler { |_params| handled << :completion }
        server.resources_subscribe_handler { |_params| handled << :subscribe }

        undeclared = server.handle({
          jsonrpc: "2.0",
          method: "completion/complete",
          params: { ref: { type: "ref/prompt", name: "test_prompt" }, argument: { name: "test_argument", value: "" } },
          id: 1,
        })
        removed = server.handle(modern_request("resources/subscribe", { uri: "https://test_resource.invalid" }))

        assert_equal([-32601, "Method not found"], undeclared[:error].values_at(:code, :message))
        assert_equal("Server does not support completions (required for completion/complete)", undeclared[:error][:data])
        assert_equal(-32601, removed[:error][:code])
        assert_equal("Method not found: resources/subscribe is not part of the modern lifecycle (SEP-2575)", removed[:error][:message])
        assert_empty(handled)

        assert_equal(["completion/complete", "resources/subscribe"], around)
        assert_equal(around, completed)
        # The refusals themselves are not reported, only what the hook raises.
        assert_equal(behavior == "raises" ? ["around_request failure"] * 2 : [], reported)
      end
    end

    test "#handle concurrent requests on a shared server report exceptions independently" do
      reported = Queue.new
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, _server_context) { reported << e.message }

      failing_tool = Tool.define(name: "concurrent_tool", description: "Raises per-thread") do |i:|
        raise "thread #{i}"
      end

      server = Server.new(name: "test_server", tools: [failing_tool], configuration: configuration)

      threads = 10.times.map do |i|
        Thread.new do
          server.handle({
            jsonrpc: "2.0",
            method: "tools/call",
            params: { name: "concurrent_tool", arguments: { i: i } },
            id: i,
          })
        end
      end
      threads.each(&:join)

      messages = []
      messages << reported.pop until reported.empty?

      assert_equal(10.times.map { |i| "thread #{i}" }.sort, messages.sort)
    end

    [false, true].each do |fail_slow_tool|
      test "#handle concurrent tools keep instrumentation per request when failure is #{fail_slow_tool}" do
        entered = Queue.new
        release = Queue.new
        completed = Queue.new
        around = Queue.new
        configuration = MCP::Configuration.new
        configuration.instrumentation_callback = ->(data) { completed << data }
        configuration.around_request = ->(data, &request_handler) do
          request_handler.call
        ensure
          around << data
        end
        slow_tool = Tool.define(name: "slow_tool") do |value:|
          entered << true
          release.pop
          raise "slow failure" if fail_slow_tool

          Tool::Response.new([{ type: "text", text: value }])
        end
        fast_tool = Tool.define(name: "fast_tool") do |value:|
          Tool::Response.new([{ type: "text", text: value }])
        end
        server = Server.new(name: "test_server", tools: [slow_tool, fast_tool], configuration: configuration)
        sessions = ["slow_client", "fast_client"].map do |name|
          session = ServerSession.new(server: server, transport: mock)
          server.handle({
            jsonrpc: "2.0",
            method: "initialize",
            params: initialize_params(clientInfo: { name: name, version: "1.0" }),
            id: name,
          }, session: session)
          completed.pop
          around.pop
          session
        end
        call = ->(id, name, value, session) do
          server.handle({
            jsonrpc: "2.0",
            method: "tools/call",
            params: { name: name, arguments: { value: value } },
            id: id,
          }, session: session)
        end

        slow_thread = Thread.new { call.call(1, "slow_tool", "slow", sessions.first) }
        Timeout.timeout(5) { entered.pop }
        fast_response = call.call(2, "fast_tool", "fast", sessions.last)
        release << true
        assert(slow_thread.join(5), "slow request did not finish")
        slow_response = slow_thread.value

        assert_equal("fast", fast_response.dig(:result, :content, 0, :text))
        if fail_slow_tool
          assert_equal(-32603, slow_response.dig(:error, :code))
        else
          assert_equal("slow", slow_response.dig(:result, :content, 0, :text))
        end
        records = 2.times.map { completed.pop(true) }
        assert_equal(["fast_tool", "slow_tool"], records.map { |data| data[:tool_name] })
        assert_equal([{ value: "fast" }, { value: "slow" }], records.map { |data| data[:tool_arguments] })
        assert_equal("fast_client", records.first.dig(:client, :name))
        refute(records.first.key?(:error))
        if fail_slow_tool
          assert_equal(:internal_error, records.last[:error])
          refute(records.last.key?(:client))
        else
          assert_equal("slow_client", records.last.dig(:client, :name))
          refute(records.last.key?(:error))
        end
        records.each do |data|
          assert_equal("tools/call", data[:method])
          assert_kind_of(Numeric, data[:duration])
          assert_same(around.pop(true), data)
        end
      ensure
        release << true
        slow_thread&.kill
        slow_thread&.join
      end
    end

    test "#define_custom_method raises an error if the method is already defined" do
      assert_raises(Server::MethodAlreadyDefinedError) do
        @server.define_custom_method(method_name: "tools/call") do
          nil
        end
      end
    end

    test "the global configuration is used if no configuration is passed to the server" do
      server = Server.new(name: "test_server")
      assert_equal MCP.configuration.instrumentation_callback,
        server.configuration.instrumentation_callback
      assert_equal MCP.configuration.exception_reporter,
        server.configuration.exception_reporter
    end

    test "the server configuration takes precedence over the global configuration" do
      configuration = MCP::Configuration.new
      local_callback = ->(data) { puts "Local callback #{data.inspect}" }
      local_exception_reporter = ->(exception, server_context) {
        puts "Local exception reporter #{exception.inspect} #{server_context.inspect}"
      }
      configuration.instrumentation_callback = local_callback
      configuration.exception_reporter = local_exception_reporter

      server = Server.new(name: "test_server", configuration: configuration)

      assert_equal local_callback, server.configuration.instrumentation_callback
      assert_equal local_exception_reporter, server.configuration.exception_reporter
    end

    test "server uses the latest handshake version when not configured" do
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }

      response = @server.handle(request)
      assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, response[:result][:protocolVersion]
    end

    test "server response does not include optional parameters when configured" do
      server = Server.new(title: "Example Server Display Name", name: "test_server", website_url: "https://example.com")
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }

      response = server.handle(request)
      server_info = response[:result][:serverInfo]

      assert_equal("Example Server Display Name", server_info[:title])
      assert_equal("https://example.com", server_info[:websiteUrl])
    end

    test "server response does not include optional parameters when not configured" do
      server = Server.new(name: "test_server")
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }

      response = server.handle(request)
      refute response[:result][:serverInfo].key?(:title)
      refute response[:result][:serverInfo].key?(:website_url)
    end

    test "server response does not include icons when icons is empty" do
      server = Server.new(name: "test_server")
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }
      response = server.handle(request)

      refute response[:result][:serverInfo].key?(:icons)
    end

    test "server response does not include icons when icons is nil" do
      server = Server.new(name: "test_server", icons: nil)
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }
      response = server.handle(request)

      refute response[:result][:serverInfo].key?(:icons)
    end

    test "server response includes icons when icons is present" do
      server = Server.new(
        name: "test_server",
        icons: [Icon.new(mime_type: "image/png", sizes: ["48x48"], src: "https://example.com", theme: "light")],
      )
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }
      response = server.handle(request)
      expected_icons = [{ mimeType: "image/png", sizes: ["48x48"], src: "https://example.com", theme: "light" }]

      assert_equal expected_icons, response[:result][:serverInfo][:icons]
    end

    test "server icons given as Hashes are converted through MCP::Icon" do
      server = Server.new(
        name: "test_server",
        icons: [{ mime_type: "image/png", sizes: ["48x48"], src: "https://example.com" }],
      )
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }
      response = server.handle(request)

      assert_equal [{ mimeType: "image/png", sizes: ["48x48"], src: "https://example.com" }], response[:result][:serverInfo][:icons]
    end

    test "server icons assigned after construction are converted through MCP::Icon" do
      server = Server.new(name: "test_server")
      server.icons = [{ mime_type: "image/png", src: "https://example.com" }]
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }
      response = server.handle(request)

      assert_equal [{ mimeType: "image/png", src: "https://example.com" }], response[:result][:serverInfo][:icons]
    end

    test "initialize reports server info changed after an earlier discovery" do
      server = Server.new(name: "original", title: "Original", version: "1")
      server.handle({ jsonrpc: "2.0", method: "server/discover", id: 1 })

      server.name = "updated"
      server.title = nil
      server.version = "2"
      server.icons = [{ src: "https://example.com/icon.png" }]
      response = server.handle({ jsonrpc: "2.0", method: "initialize", id: 2, params: initialize_params })

      assert_equal({ name: "updated", version: "2", icons: [{ src: "https://example.com/icon.png" }] }, response.dig(:result, :serverInfo))
    end

    test "initialize reports server info changed after construction with a pinned protocol version" do
      # Validation against a pinned version reads the server info while the server is constructed.
      server = Server.new(name: "original", version: "1", configuration: Configuration.new(protocol_version: "2025-06-18"))

      server.version = "2"
      response = server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })

      assert_equal "2", response.dig(:result, :serverInfo, :version)
    end

    test "server icons given as Hashes are validated when built or assigned" do
      expected_message = 'icons[0]: The value of sizes must be an Array of Strings such as ["48x48"] or ["any"] (got String).'

      exception = assert_raises(ArgumentError) do
        Server.new(name: "test_server", icons: [{ src: "https://example.com", sizes: "51x51" }])
      end
      assert_equal expected_message, exception.message

      server = Server.new(name: "test_server")
      exception = assert_raises(ArgumentError) do
        server.icons = [{ src: "https://example.com", sizes: "51x51" }]
      end
      assert_equal expected_message, exception.message
    end

    test "resources defined on the server validate icons given as Hashes" do
      server = Server.new(name: "test_server")

      exception = assert_raises(ArgumentError) do
        server.define_resource(uri: "file:///test.txt", name: "resource", icons: [{ src: "https://example.com", sizes: "51x51" }])
      end

      assert_equal('icons[0]: The value of sizes must be an Array of Strings such as ["48x48"] or ["any"] (got String).', exception.message)
    end

    test "resource templates defined on the server validate icons given as Hashes" do
      server = Server.new(name: "test_server")

      exception = assert_raises(ArgumentError) do
        server.define_resource_template(
          uri_template: "file:///{path}",
          name: "resource_template",
          icons: [{ src: "https://example.com", sizes: "51x51" }],
        )
      end

      assert_equal('icons[0]: The value of sizes must be an Array of Strings such as ["48x48"] or ["any"] (got String).', exception.message)
    end

    test "server uses default version when not configured" do
      server = Server.new(name: "test_server")
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }

      response = server.handle(request)
      assert_equal Server::DEFAULT_VERSION, response[:result][:serverInfo][:version]
    end

    test "server uses instructions when not configured" do
      server = Server.new(name: "test_server")
      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params,
      }

      response = server.handle(request)
      refute response[:result].key?(:instructions)
    end

    test "server uses description when configured with protocol version 2025-11-25" do
      configuration = Configuration.new(protocol_version: "2025-11-25")
      server = Server.new(description: "This is the MCP server used during tests.", name: "test_server", configuration: configuration)
      assert_equal("This is the MCP server used during tests.", server.description)
    end

    test "raises error if description is used with protocol version 2025-06-18" do
      configuration = Configuration.new(protocol_version: "2025-06-18")

      exception = assert_raises(ArgumentError) do
        Server.new(description: "This is the MCP server used during tests.", name: "test_server", configuration: configuration)
      end
      assert_equal("Error occurred in server_info. `description` is not supported in protocol version 2025-06-18 or earlier", exception.message)
    end

    test "server uses instructions when configured with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")
      server = Server.new(name: "test_server", instructions: "The server instructions.", configuration: configuration)
      assert_equal("The server instructions.", server.instructions)
    end

    test "raises error if instructions are used with protocol version 2024-11-05" do
      configuration = Configuration.new(protocol_version: "2024-11-05")

      exception = assert_raises(ArgumentError) do
        Server.new(name: "test_server", instructions: "The server instructions.", configuration: configuration)
      end
      assert_equal("`instructions` supported by protocol version 2025-03-26 or higher", exception.message)
    end

    test "server uses annotations when configured with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")
      server = Server.new(name: "test_server", configuration: configuration)
      server.define_tool(
        name: "defined_tool",
        annotations: { title: "test server" },
      )
      assert_equal({ destructiveHint: true, idempotentHint: false, openWorldHint: true, readOnlyHint: false, title: "test server" }, server.tools.first[1].annotations.to_h)
    end

    test "raises error if annotations are used with protocol version 2024-11-05" do
      configuration = Configuration.new(protocol_version: "2024-11-05")
      exception = assert_raises(ArgumentError) do
        server = Server.new(name: "test_server", configuration: configuration)
        server.define_tool(
          name: "defined_tool",
          annotations: { title: "test server" },
        )
      end
      assert_equal("Error occurred in defined_tool. `annotations` are supported by protocol version 2025-03-26 or higher", exception.message)
    end

    test "raises error if `title` of `server_info` is used with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")

      exception = assert_raises(ArgumentError) do
        Server.new(name: "test_server", title: "Example Server Display Name", configuration: configuration)
      end
      assert_equal("Error occurred in server_info. `title` or `website_url` are not supported in protocol version 2025-03-26 or earlier", exception.message)
    end

    test "raises error if `website_url` of `server_info` is used with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")

      exception = assert_raises(ArgumentError) do
        Server.new(name: "test_server", website_url: "https://example.com", configuration: configuration)
      end
      assert_equal("Error occurred in server_info. `title` or `website_url` are not supported in protocol version 2025-03-26 or earlier", exception.message)
    end

    test "raises error if `title` of tool is used with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")
      server = Server.new(name: "test_server", configuration: configuration)

      exception = assert_raises(ArgumentError) do
        server.define_tool(
          name: "example",
          title: "Test tool",
        )
      end
      assert_equal("Error occurred in Test tool. `title` is not supported in protocol version 2025-03-26 or earlier", exception.message)
      assert_empty(server.tools)
      server.define_tool(name: "example") {}
      assert_equal(["example"], server.tools.keys)
    end

    test "raises error if `title` of prompt is used with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")
      server = Server.new(name: "test_server", configuration: configuration)

      exception = assert_raises(ArgumentError) do
        server.define_prompt(
          title: "Test prompt",
        )
      end
      assert_equal("Error occurred in Test prompt. `title` is not supported in protocol version 2025-03-26 or earlier", exception.message)
    end

    test "raises error if `title` of resource is used with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")

      resource = Resource.new(
        uri: "https://test_resource.invalid",
        name: "test-resource",
        title: "Test resource",
      )
      exception = assert_raises(ArgumentError) do
        Server.new(name: "test_server", resources: [resource], configuration: configuration)
      end
      assert_equal("Error occurred in Test resource. `title` is not supported in protocol version 2025-03-26 or earlier", exception.message)
    end

    test "raises error if `title` of class-based resource is used with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")

      resource = Resource.define(
        uri: "https://test_resource.invalid",
        name: "test-resource",
        title: "Test resource",
      )
      exception = assert_raises(ArgumentError) do
        Server.new(name: "test_server", resources: [resource], configuration: configuration)
      end
      assert_equal("Error occurred in Test resource. `title` is not supported in protocol version 2025-03-26 or earlier", exception.message)
    end

    test "allows `$ref` in tool input schema with protocol version 2025-11-25" do
      tool = Tool.define(
        name: "ref_tool",
        description: "Tool with $ref",
        input_schema: {
          type: "object",
          "$defs": { address: { type: "object", properties: { city: { type: "string" } } } },
          properties: { address: { "$ref": "#/$defs/address" } },
        },
      )
      configuration = Configuration.new(protocol_version: "2025-11-25")

      assert_nothing_raised do
        Server.new(name: "test_server", tools: [tool], configuration: configuration)
      end
    end

    test "raises error if `$ref` in tool input schema is used with protocol version 2025-06-18" do
      tool = Tool.define(
        name: "ref_tool",
        description: "Tool with $ref",
        input_schema: {
          type: "object",
          "$defs": { address: { type: "object", properties: { city: { type: "string" } } } },
          properties: { address: { "$ref": "#/$defs/address" } },
        },
      )
      configuration = Configuration.new(protocol_version: "2025-06-18")

      exception = assert_raises(ArgumentError) do
        Server.new(name: "test_server", tools: [tool], configuration: configuration)
      end
      assert_equal(
        "Error occurred in ref_tool. `$ref` in input schemas is supported by protocol version 2025-11-25 or higher",
        exception.message,
      )
    end

    test "raises error if `title` of resource template is used with protocol version 2025-03-26" do
      configuration = Configuration.new(protocol_version: "2025-03-26")

      resource = Resource.new(
        uri: "https://test_resource.invalid",
        name: "test-resource",
        title: "Test resource template",
      )
      exception = assert_raises(ArgumentError) do
        Server.new(name: "test_server", resources: [resource], configuration: configuration)
      end
      assert_equal("Error occurred in Test resource template. `title` is not supported in protocol version 2025-03-26 or earlier", exception.message)
    end

    test "#define_tool adds a tool to the server" do
      @server.define_tool(
        name: "defined_tool",
        description: "Defined tool",
        input_schema: { type: "object", properties: { message: { type: "string" } }, required: ["message"] },
        output_schema: { type: "object", properties: { response: { type: "string" } }, required: ["response"] },
        meta: { foo: "bar" },
      ) do |message:|
        Tool::Response.new({ "response" => message })
      end

      stored_tool = @server.tools["defined_tool"]
      assert_not_nil(stored_tool)
      assert_equal(MCP::Tool::OutputSchema.new({ type: "object", properties: { response: { type: "string" } }, required: ["response"] }), stored_tool.output_schema)

      response = @server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "defined_tool", arguments: { message: "success" } },
        id: 1,
      })

      assert_equal({ content: { "response" => "success" }, isError: false }, response[:result])
    end

    test "#define_tool includes icons in the listed tool" do
      @server.define_tool(name: "with_icons", icons: [{ src: "https://example.com/icon.png", mimeType: "image/png" }]) {}
      response = @server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 })
      tools = response.fetch(:result).fetch(:tools).to_h { |tool| [tool[:name], tool] }

      assert_equal([{ mimeType: "image/png", src: "https://example.com/icon.png" }], tools.fetch("with_icons").fetch(:icons))
    end

    test "#define_tool preserves the registered tool after a duplicate definition" do
      server = Server.new(name: "test")
      server.define_tool(name: "example", description: "original") { Tool::Response.new("original") }
      tools = server.tools
      original = tools.fetch("example")

      assert_raises(ToolNotUnique) do
        server.define_tool(name: "example", description: "replacement") { Tool::Response.new("replacement") }
      end

      assert_same(tools, server.tools)
      assert_same(original, tools.fetch("example"))
      list = server.handle({ jsonrpc: "2.0", id: 1, method: "tools/list" })
      assert_equal("original", list.fetch(:result).fetch(:tools).first.fetch(:description))
      call = server.handle({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "example" } })
      assert_equal("original", call.dig(:result, :content))
      server.define_tool(name: "another") {}
      assert_equal(["example", "another"], tools.keys)
    end

    test "#define_tool adds a tool with duplicated tool name to the server" do
      error = assert_raises(MCP::ToolNotUnique) do
        @server.define_tool(
          name: "test_tool", # NOTE: Already registered tool name
          description: "Defined tool",
          input_schema: { type: "object", properties: { message: { type: "string" } }, required: ["message"] },
          meta: { foo: "bar" },
        ) do |message:|
          Tool::Response.new(message)
        end
      end
      assert_match(/\ATool names should be unique. Use `tool_name` to assign unique names to/, error.message)
    end

    test "#define_tool call definition allows tool arguments and server context" do
      @server.server_context = { user_id: "123" }

      @server.define_tool(
        name: "defined_tool",
        description: "Defined tool",
        input_schema: { type: "object", properties: { message: { type: "string" } }, required: ["message"] },
      ) do |message:, server_context:|
        Tool::Response.new("success #{message} #{server_context[:user_id]}")
      end

      response = @server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        params: { name: "defined_tool", arguments: { message: "hello" } },
        id: 1,
      })

      assert_equal({ content: "success hello 123", isError: false }, response[:result])
    end

    test "#define_prompt includes metadata in the listed prompt" do
      @server.define_prompt(name: "annotated", meta: { category: "example" }) {}
      response = @server.handle({ jsonrpc: "2.0", method: "prompts/list", id: 1 })
      prompts = response.fetch(:result).fetch(:prompts).to_h { |prompt| [prompt[:name], prompt] }

      assert_equal({ category: "example" }, prompts.fetch("annotated").fetch(:_meta))
      refute(prompts.fetch("test_prompt").key?(:_meta))
    end

    test "#define_prompt includes icons in the listed prompt" do
      @server.define_prompt(name: "with_icons", icons: [{ src: "https://example.com/icon.png", mimeType: "image/png" }]) {}
      response = @server.handle({ jsonrpc: "2.0", method: "prompts/list", id: 1 })
      prompts = response.fetch(:result).fetch(:prompts).to_h { |prompt| [prompt[:name], prompt] }

      assert_equal([{ mimeType: "image/png", src: "https://example.com/icon.png" }], prompts.fetch("with_icons").fetch(:icons))
    end

    test "#define_prompt adds a tool to the server" do
      @server.define_prompt(name: "defined_prompt", description: "Defined prompt", arguments: []) do
        Prompt::Result.new(
          description: "a prompt description",
          messages: [Prompt::Message.new(role: "user", content: Content::Text.new("a prompt message"))],
        )
      end

      response = @server.handle({
        jsonrpc: "2.0",
        method: "prompts/get",
        params: { name: "defined_prompt", arguments: {} },
        id: 1,
      })

      assert_equal(
        {
          description: "a prompt description",
          messages: [{ role: "user", content: { text: "a prompt message", type: "text" } }],
        },
        response[:result],
      )
    end

    test "server protocol version can be overridden via configuration" do
      custom_version = "2025-03-26"
      configuration = Configuration.new(protocol_version: custom_version)
      server = Server.new(name: "test_server", configuration: configuration)

      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(protocolVersion: "1999-01-01"),
      }

      response = server.handle(request)
      assert_equal custom_version, response[:result][:protocolVersion]
    end

    test "server negotiates protocol version when client requests a supported version" do
      server = Server.new(name: "test_server")

      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(protocolVersion: "2025-06-18"),
      }

      response = server.handle(request)
      assert_equal "2025-06-18", response[:result][:protocolVersion]
    end

    test "server falls back to the latest handshake version when client requests unsupported version" do
      server = Server.new(name: "test_server")

      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(protocolVersion: "1999-01-01"),
      }

      response = server.handle(request)
      assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, response[:result][:protocolVersion]
    end

    test "server counter-offers 2025-11-25 when the client requests 2026-07-28 via initialize" do
      # Per the SEP-2575 era model, `initialize` negotiates legacy versions only: a modern version carries
      # its own version on every request and has no handshake at all. The TypeScript and Python servers
      # answer the same way.
      server = Server.new(name: "test_server")

      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(protocolVersion: "2026-07-28"),
      }

      response = server.handle(request)
      assert_equal "2025-11-25", response[:result][:protocolVersion]
    end

    test "server removes description and icons from server_info when negotiating to 2025-06-18" do
      server = Server.new(
        name: "test_server",
        description: "A test server",
        icons: [Icon.new(src: "https://example.com/icon.png")],
      )

      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(protocolVersion: "2025-06-18"),
      }

      response = server.handle(request)
      assert_equal "2025-06-18", response[:result][:protocolVersion]
      refute response[:result][:serverInfo].key?(:description)
      refute response[:result][:serverInfo].key?(:icons)
    end

    test "server removes title and websiteUrl when negotiating to 2025-03-26" do
      server = Server.new(name: "test_server", title: "Test Server", website_url: "https://example.com")

      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(protocolVersion: "2025-03-26"),
      }

      response = server.handle(request)
      assert_equal "2025-03-26", response[:result][:protocolVersion]
      refute response[:result][:serverInfo].key?(:title)
      refute response[:result][:serverInfo].key?(:websiteUrl)
    end

    test "server removes instructions when negotiating to 2024-11-05" do
      server = Server.new(name: "test_server", instructions: "Some instructions")

      request = {
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: initialize_params(protocolVersion: "2024-11-05"),
      }

      response = server.handle(request)
      assert_equal "2024-11-05", response[:result][:protocolVersion]
      refute response[:result].key?(:instructions)
    end

    test "tools/call returns tool execution error for missing arguments" do
      configuration = Configuration.new(validate_tool_call_arguments: true)
      configuration.instrumentation_callback = instrumentation_helper.callback
      server = Server.new(tools: [TestTool], configuration: configuration)

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "test_tool",
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert_nil response[:error]
      assert(response[:result][:isError])
      assert_equal "text", response[:result][:content][0][:type]
      assert_includes response[:result][:content][0][:text], "Missing required arguments"
      assert_instrumentation_data({
        method: "tools/call",
        tool_name: "test_tool",
        tool_arguments: {},
        error: :missing_required_arguments,
      })
    end

    test "tools/call returns tool execution error for invalid arguments when validate_tool_call_arguments is true" do
      configuration = Configuration.new(validate_tool_call_arguments: true)
      configuration.instrumentation_callback = instrumentation_helper.callback
      server = Server.new(tools: [TestTool], configuration: configuration)

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "test_tool",
            arguments: { message: 123 },
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert_nil response[:error]
      assert(response[:result][:isError])
      assert_equal "text", response[:result][:content][0][:type]
      assert_includes response[:result][:content][0][:text], "Invalid arguments"
      assert_instrumentation_data({
        method: "tools/call",
        tool_name: "test_tool",
        tool_arguments: { message: 123 },
        error: :invalid_schema,
      })
    end

    test "tools/call refuses arguments with more elements than max_tool_call_argument_elements and does not run the tool" do
      calls = 0
      configuration = Configuration.new(max_tool_call_argument_elements: 4)
      configuration.instrumentation_callback = instrumentation_helper.callback
      server = Server.new(name: "test_server", configuration: configuration)
      server.define_tool(name: "tag", input_schema: { properties: { tags: { type: "array" } } }) do |**|
        calls += 1
        Tool::Response.new([{ type: "text", text: "OK" }])
      end
      call = ->(tags) do
        server.handle({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "tag", arguments: { tags: tags } } })[:result]
      end

      # `tags` itself is one of the four.
      refute call.call([1, 2, 3])[:isError]
      assert_equal 1, calls

      [[1, 2, 3, 4], [[1, 2, 3]], [{ a: 1, b: 2, c: 3 }]].each do |tags|
        result = call.call(tags)

        assert result[:isError], tags.inspect
        assert_equal(
          "Invalid arguments: the arguments contain more than the maximum of 4 elements",
          result[:content][0][:text],
        )
        assert_instrumentation_data({
          method: "tools/call",
          tool_name: "tag",
          tool_arguments: { tags: tags },
          error: :too_many_argument_elements,
        })
      end
      assert_equal 1, calls
    end

    test "tools/call applies max_tool_call_argument_elements without argument validation, and nil removes it" do
      run = ->(**options) do
        server = Server.new(name: "test_server", configuration: Configuration.new(**options))
        server.define_tool(name: "tag", input_schema: { properties: { tags: { type: "array" } } }) do |**|
          Tool::Response.new([{ type: "text", text: "OK" }])
        end
        params = { name: "tag", arguments: { tags: [1] * 25_000 } }
        server.handle({ jsonrpc: "2.0", id: 1, method: "tools/call", params: params }).dig(:result, :isError)
      end

      assert run.call
      assert run.call(validate_tool_call_arguments: false)
      refute run.call(validate_tool_call_arguments: false, max_tool_call_argument_elements: nil)
    end

    test "tools/call answers with a short text however many arguments do not match and however long their keys are" do
      server = Server.new(name: "test_server")
      server.define_tool(
        name: "tag",
        input_schema: { additionalProperties: { type: "array", items: { type: "string" } } },
      ) { |**| flunk }

      [{ tags: [0] * 1_000 }, { ("k" * 100_000).to_sym => [0] * 100 }].each do |arguments|
        result = server.handle(
          { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "tag", arguments: arguments } },
        )[:result]

        assert result[:isError]
        assert_operator result[:content][0][:text].length, :<, 11_000
      end
    end

    test "tools/call returns tool execution error for nested schema validation failure" do
      server = Server.new(
        tools: [ComplexTypesTool],
        configuration: Configuration.new(validate_tool_call_arguments: true),
      )

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "complex_types_tool",
            arguments: {
              numbers: [1, 2, 3],
              strings: ["a", "b", "c"],
              objects: [{ name: 123 }],
            },
          },
        },
      )

      assert_nil response[:error]
      assert(response[:result][:isError])
      assert_equal "text", response[:result][:content][0][:type]
      assert_includes response[:result][:content][0][:text], "Invalid arguments"
    end

    test "tools/call skips argument validation when validate_tool_call_arguments is false" do
      server = Server.new(
        tools: [TestTool],
        configuration: Configuration.new(validate_tool_call_arguments: false),
      )

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "test_tool",
            arguments: { message: 123 },
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert response[:result], "Expected result key in response"
      assert_equal "text", response[:result][:content][0][:type]
      assert_equal "OK", response[:result][:content][0][:content]
    end

    test "tools/call validates arguments with complex types" do
      server = Server.new(
        tools: [ComplexTypesTool],
        configuration: Configuration.new(validate_tool_call_arguments: true),
      )

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "complex_types_tool",
            arguments: {
              numbers: [1, 2, 3],
              strings: ["a", "b", "c"],
              objects: [{ name: "test" }],
            },
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert response[:result], "Expected result key in response"
      assert_equal "text", response[:result][:content][0][:type]
      assert_equal "OK", response[:result][:content][0][:content]
    end

    test "tools/call allows additional properties by default" do
      server = Server.new(
        tools: [TestTool],
        configuration: Configuration.new(validate_tool_call_arguments: true),
      )

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "test_tool",
            arguments: {
              message: "Hello, world!",
              other_property: "I am allowed",
            },
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert response[:result], "Expected result key in response"
      assert_equal "text", response[:result][:content][0][:type]
      assert_equal "OK", response[:result][:content][0][:content]
    end

    test "tools/call allows additional properties by default for a tool that takes only its declared keywords" do
      tool = Tool.define(
        name: "keyword_tool",
        input_schema: { properties: { message: { type: "string" } }, required: ["message"] },
      ) do |message:, server_context:|
        Tool::Response.new([{ type: "text", text: "Message: #{message}" }])
      end
      server = Server.new(tools: [tool])

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "keyword_tool",
            arguments: {
              message: "Hello, world!",
              other_property: "I am allowed",
            },
          },
        },
      )

      assert_nil response[:error]
      refute response[:result][:isError]
      assert_equal "Message: Hello, world!", response[:result][:content][0][:text]
    end

    test "tools/call leaves out additional properties for a tool without parameters" do
      tool = Tool.define(name: "ping") { Tool::Response.new([{ type: "text", text: "pong" }]) }
      server = Server.new(tools: [tool])

      response = server.handle(modern_request("tools/call", { name: "ping", arguments: { extra: "allowed" } }))

      assert_nil response[:error]
      assert_equal "pong", response.dig(:result, :content, 0, :text)
    end

    test "tools/call passes the argument hash to a positional parameter" do
      tool = Tool.define(name: "echo") do |arguments|
        Tool::Response.new([{ type: "text", text: arguments.fetch(:extra) }])
      end
      server = Server.new(tools: [tool])

      response = server.handle(modern_request("tools/call", { name: "echo", arguments: { extra: "allowed" } }))

      assert_equal "allowed", response.dig(:result, :content, 0, :text)
    end

    test "tools/call passes an empty argument hash to a positional parameter" do
      tool = Tool.define(name: "count") do |arguments|
        Tool::Response.new([{ type: "text", text: arguments.fetch(:limit, 10).to_s }])
      end
      with_context = Tool.define(name: "count_with_context") do |arguments, server_context:|
        Tool::Response.new([{ type: "text", text: [arguments, server_context.class].inspect }])
      end
      server = Server.new(tools: [tool, with_context])

      [{ name: "count", arguments: {} }, { name: "count" }].each do |params|
        response = server.handle(modern_request("tools/call", params))

        assert_equal "10", response.dig(:result, :content, 0, :text)
      end
      response = server.handle(modern_request("tools/call", { name: "count_with_context", arguments: {} }))

      assert_equal "[{}, MCP::ServerContext]", response.dig(:result, :content, 0, :text)
    end

    test "tools/call passes every argument to a positional parameter next to server_context" do
      received = nil
      tool = Tool.define(name: "count") do |arguments, server_context:|
        received = [arguments, server_context.class]
        Tool::Response.new([])
      end
      server = Server.new(tools: [tool])

      server.handle(modern_request("tools/call", { name: "count", arguments: { limit: 5, server_context: "spoofed" } }))

      assert_equal([{ limit: 5, server_context: "spoofed" }, ServerContext], received)
    end

    test "tools/call leaves out additional properties for a tool with positional and keyword parameters" do
      tool = Tool.define(name: "mixed") do |*_rest, value:|
        Tool::Response.new([{ type: "text", text: value }])
      end
      server = Server.new(tools: [tool])

      response = server.handle(modern_request("tools/call", { name: "mixed", arguments: { value: "hello", extra: "allowed" } }))

      assert_equal "hello", response.dig(:result, :content, 0, :text)
    end

    test "tools/call returns tool execution error when additionalProperties set to false" do
      server = Server.new(
        tools: [TestToolWithAdditionalPropertiesSetToFalse],
        configuration: Configuration.new(validate_tool_call_arguments: true),
      )

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "test_tool_with_additional_properties_set_to_false",
            arguments: {
              message: "Hello, world!",
              extra: 123,
            },
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert_nil response[:error]
      assert(response[:result][:isError])
      assert_equal "text", response[:result][:content][0][:type]
      assert_includes response[:result][:content][0][:text], "Invalid arguments"
    end

    test "tools/call skips output schema validation by default" do
      tool = Tool.define(
        name: "invalid_structured_content_tool",
        output_schema: {
          type: "object",
          properties: { result: { type: "string" } },
          required: ["result"],
        },
      ) do
        Tool::Response.new(
          [{ type: "text", text: "ok" }],
          structured_content: { result: 123 },
        )
      end
      server = Server.new(tools: [tool])

      response = server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "invalid_structured_content_tool" },
      })

      assert_nil response[:error]
      assert_equal({ result: 123 }, response[:result][:structuredContent])
    end

    test "tools/call validates structuredContent against output schema when enabled" do
      tool = Tool.define(
        name: "valid_structured_content_tool",
        output_schema: {
          type: "object",
          properties: { result: { type: "string" } },
          required: ["result"],
        },
      ) do
        Tool::Response.new(
          [{ type: "text", text: "ok" }],
          structured_content: { result: "success" },
        )
      end
      server = Server.new(
        tools: [tool],
        configuration: Configuration.new(validate_tool_call_results: true),
      )

      response = server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "valid_structured_content_tool" },
      })

      assert_nil response[:error]
      assert_equal({ result: "success" }, response[:result][:structuredContent])
    end

    test "tools/call validates structuredContent against an output schema whose root is a $dynamicRef" do
      tool = Tool.define(
        name: "dynamic_ref_tool",
        output_schema: {
          "$dynamicRef": "#vector",
          "$defs": { vector: { "$dynamicAnchor": "vector", type: "array", items: { type: "number" } } },
        },
      ) do
        Tool::Response.new([{ type: "text", text: "[1, 2]" }], structured_content: [1, 2])
      end
      server = Server.new(
        tools: [tool],
        configuration: Configuration.new(validate_tool_call_results: true),
      )

      listed = server.handle({ jsonrpc: "2.0", id: 1, method: "tools/list" })[:result][:tools].first
      refute listed[:outputSchema].key?(:type)

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: { name: "dynamic_ref_tool" },
      })

      assert_nil response[:error]
      assert_equal [1, 2], response[:result][:structuredContent]
    end

    test "tools/call returns JSON-RPC error for invalid structuredContent when output schema validation is enabled" do
      tool = Tool.define(
        name: "invalid_structured_content_tool",
        output_schema: {
          type: "object",
          properties: { result: { type: "string" } },
          required: ["result"],
        },
      ) do
        Tool::Response.new(
          [{ type: "text", text: "ok" }],
          structured_content: { result: 123 },
        )
      end
      server = Server.new(
        tools: [tool],
        configuration: Configuration.new(validate_tool_call_results: true),
      )

      response = server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "invalid_structured_content_tool" },
      })

      assert_nil response[:result]
      assert_equal(-32603, response[:error][:code])
      assert_equal "Internal error", response[:error][:message]
      assert_equal "Internal error calling tool invalid_structured_content_tool", response[:error][:data]
    end

    test "tools/call returns JSON-RPC error when output schema validation is enabled and structuredContent is missing" do
      tool = Tool.define(
        name: "missing_structured_content_tool",
        output_schema: {
          type: "object",
          properties: { result: { type: "string" } },
          required: ["result"],
        },
      ) do
        Tool::Response.new([{ type: "text", text: "ok" }])
      end
      server = Server.new(
        tools: [tool],
        configuration: Configuration.new(validate_tool_call_results: true),
      )

      response = server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "missing_structured_content_tool" },
      })

      assert_nil response[:result]
      assert_equal(-32603, response[:error][:code])
      assert_equal "Internal error", response[:error][:message]
      assert_equal "Internal error calling tool missing_structured_content_tool", response[:error][:data]
    end

    test "tools/call skips output schema validation for error responses" do
      tool = Tool.define(
        name: "error_response_tool",
        output_schema: {
          type: "object",
          properties: { result: { type: "string" } },
          required: ["result"],
        },
      ) do
        Tool::Response.new(
          [{ type: "text", text: "failed" }],
          error: true,
          structured_content: { result: 123 },
        )
      end
      server = Server.new(
        tools: [tool],
        configuration: Configuration.new(validate_tool_call_results: true),
      )

      response = server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "error_response_tool" },
      })

      assert_nil response[:error]
      assert response[:result][:isError]
      assert_equal({ result: 123 }, response[:result][:structuredContent])
    end

    test "tools/call returns JSON-RPC -32602 protocol error when tool is not found" do
      server = Server.new(
        tools: [TestTool],
      )

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "unknown_tool",
            arguments: {},
          },
        },
      )

      assert_nil response[:result]
      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "Tool not found: unknown_tool"
    end

    test "#handle completion/complete returns default completion result" do
      prompt = Prompt.define(name: "test") {}
      server = Server.new(
        name: "test_server",
        prompts: [prompt],
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      request = {
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "test" },
          argument: { name: "arg", value: "val" },
        },
      }
      response = server.handle(request)
      next_response = server.handle(request.merge(id: 3))

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: { completion: { values: [], hasMore: false } },
        },
        response,
      )
      completion = response.fetch(:result).fetch(:completion)
      next_completion = next_response.fetch(:result).fetch(:completion)
      refute_same(completion, next_completion)
      refute_same(completion.fetch(:values), next_completion.fetch(:values))
    end

    test "#handle completion/complete with custom handler for ref/prompt" do
      prompt = Prompt.define(
        name: "code_review",
        arguments: [Prompt::Argument.new(name: "language", required: true)],
      ) {}
      server = Server.new(
        name: "test_server",
        prompts: [prompt],
        capabilities: { completions: {} },
      )

      server.completion_handler do |_params|
        { completion: { values: ["python", "pytorch", "pyside"], total: 10, hasMore: true } }
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "code_review" },
          argument: { name: "language", value: "py" },
        },
      })

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: { completion: { values: ["python", "pytorch", "pyside"], total: 10, hasMore: true } },
        },
        response,
      )
    end

    test "#handle completion/complete with custom handler for ref/resource" do
      template = ResourceTemplate.new(
        uri_template: "file:///{path}",
        name: "file",
      )
      server = Server.new(
        name: "test_server",
        resource_templates: [template],
        capabilities: { completions: {} },
      )

      server.completion_handler do |_params|
        { completion: { values: ["file:///src", "file:///spec"], hasMore: false } }
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/resource", uri: "file:///{path}" },
          argument: { name: "path", value: "s" },
        },
      })

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: { completion: { values: ["file:///src", "file:///spec"], hasMore: false } },
        },
        response,
      )
    end

    test "#handle completion/complete passes context arguments to handler" do
      prompt = Prompt.define(
        name: "code_review",
        arguments: [
          Prompt::Argument.new(name: "language", required: true),
          Prompt::Argument.new(name: "framework", required: false),
        ],
      ) {}
      server = Server.new(
        name: "test_server",
        prompts: [prompt],
        capabilities: { completions: {} },
      )

      received_params = nil
      server.completion_handler do |params|
        received_params = params
        { completion: { values: ["flask"], hasMore: false } }
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "code_review" },
          argument: { name: "framework", value: "fla" },
          context: { arguments: { language: "python" } },
        },
      })

      assert_equal({ language: "python" }, received_params.dig(:context, :arguments))
    end

    test "#handle completion/complete truncates values exceeding 100 items" do
      prompt = Prompt.define(name: "test") {}
      server = Server.new(
        name: "test_server",
        prompts: [prompt],
        capabilities: { completions: {} },
      )

      server.completion_handler do |_params|
        { completion: { values: (1..150).map(&:to_s), hasMore: false } }
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "test" },
          argument: { name: "arg", value: "" },
        },
      })

      completion = response[:result][:completion]
      assert_equal 100, completion[:values].length
      assert_equal "1", completion[:values].first
      assert_equal "100", completion[:values].last
      assert(completion[:hasMore])
      assert_equal 150, completion[:total]
    end

    test "#handle completion/complete returns error for nonexistent prompt" do
      server = Server.new(
        name: "test_server",
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "nonexistent" },
          argument: { name: "arg", value: "val" },
        },
      })

      assert_equal(-32_602, response[:error][:code])
    end

    test "#handle completion/complete returns error for nonexistent resource template" do
      server = Server.new(
        name: "test_server",
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/resource", uri: "unknown://template" },
          argument: { name: "arg", value: "val" },
        },
      })

      assert_equal(-32_602, response[:error][:code])
    end

    test "#handle completion/complete resource-not-found error carries the uri in error data" do
      server = Server.new(
        name: "test_server",
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/resource", uri: "unknown://template" },
          argument: { name: "arg", value: "val" },
        },
      })

      assert_equal(-32602, response[:error][:code])
      assert_equal("Resource not found: unknown://template", response[:error][:message])
      assert_equal({ uri: "unknown://template" }, response[:error][:data])
    end

    test "#handle completion/complete returns error for invalid ref type" do
      server = Server.new(
        name: "test_server",
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/invalid" },
          argument: { name: "arg", value: "val" },
        },
      })

      assert_equal(-32_602, response[:error][:code])
    end

    test "#handle completion/complete answers a ref member that is not a string without repeating it" do
      server = Server.new(
        name: "test_server",
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      [5, [1], { a: 1 }, nil, 10**20_000].each do |value|
        [
          { type: value },
          { type: "ref/prompt", name: value },
          { type: "ref/resource", uri: value },
        ].each do |ref|
          response = server.handle({
            jsonrpc: "2.0",
            id: 2,
            method: "completion/complete",
            params: {
              ref: ref,
              argument: { name: "arg", value: "val" },
            },
          })

          assert_equal({ code: -32602, message: "Invalid params", data: "Missing or invalid ref" }, response[:error])
          refute_match(/\d{20}/, JSON.generate(response))
        end
      end
    end

    test "#handle completion/complete returns error for missing ref" do
      server = Server.new(
        name: "test_server",
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: {},
          argument: { name: "arg", value: "val" },
        },
      })

      assert_equal(-32_602, response[:error][:code])
    end

    test "#handle completion/complete with custom handler for ref/resource with resource URI" do
      resource = Resource.new(
        uri: "file:///README.md",
        name: "readme",
      )
      server = Server.new(
        name: "test_server",
        resources: [resource],
        capabilities: { completions: {} },
      )

      server.completion_handler do |_params|
        { completion: { values: ["file:///README.md"], hasMore: false } }
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/resource", uri: "file:///README.md" },
          argument: { name: "path", value: "R" },
        },
      })

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: { completion: { values: ["file:///README.md"], hasMore: false } },
        },
        response,
      )
    end

    test "#handle completion/complete returns error for missing argument" do
      prompt = Prompt.define(name: "test") {}
      server = Server.new(
        name: "test_server",
        prompts: [prompt],
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "test" },
        },
      })

      assert_equal(-32_602, response[:error][:code])
    end

    test "#handle completion/complete returns error for missing argument value" do
      prompt = Prompt.define(name: "test") {}
      server = Server.new(
        name: "test_server",
        prompts: [prompt],
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "test" },
          argument: { name: "arg" },
        },
      })

      assert_equal(-32_602, response[:error][:code])
    end

    test "#handle completion/complete returns default when handler returns nil" do
      prompt = Prompt.define(name: "test") {}
      server = Server.new(
        name: "test_server",
        prompts: [prompt],
        capabilities: { completions: {} },
      )

      server.completion_handler do |_params|
        nil
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      request = {
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "test" },
          argument: { name: "arg", value: "" },
        },
      }
      response = server.handle(request)
      next_response = server.handle(request.merge(id: 3))

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: { completion: { values: [], hasMore: false } },
        },
        response,
      )
      completion = response.fetch(:result).fetch(:completion)
      next_completion = next_response.fetch(:result).fetch(:completion)
      refute_same(completion, next_completion)
      refute_same(completion.fetch(:values), next_completion.fetch(:values))
    end

    test "#handle completion/complete with string-keyed handler result" do
      prompt = Prompt.define(name: "test") {}
      server = Server.new(
        name: "test_server",
        prompts: [prompt],
        capabilities: { completions: {} },
      )

      server.completion_handler do |_params|
        { "completion" => { "values" => ["alpha", "beta"], "hasMore" => true } }
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "test" },
          argument: { name: "arg", value: "" },
        },
      })

      assert_equal ["alpha", "beta"], response[:result][:completion][:values]
      assert response[:result][:completion][:hasMore]
    end

    test "#handle completion/complete returns invalid params for non-Hash params" do
      server = Server.new(
        name: "test_server",
        prompts: [],
        capabilities: { completions: {} },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: "invalid",
      })

      assert_equal(-32602, response[:error][:code])
    end

    test "#handle completion/complete returns error when completions capability is not declared" do
      server = Server.new(
        name: "test_server",
        prompts: [],
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "completion/complete",
        params: {
          ref: { type: "ref/prompt", name: "test" },
          argument: { name: "arg", value: "" },
        },
      })

      assert response[:error]
      assert_includes response[:error][:data], "completions"
    end

    test "#handle resources/subscribe returns empty result" do
      server = Server.new(
        name: "test_server",
        capabilities: { resources: { subscribe: true } },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "resources/subscribe",
        params: { uri: "https://example.com/resource" },
      })

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: {},
        },
        response,
      )
    end

    test "#handle resources/unsubscribe returns empty result" do
      server = Server.new(
        name: "test_server",
        capabilities: { resources: { subscribe: true } },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "resources/unsubscribe",
        params: { uri: "https://example.com/resource" },
      })

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: {},
        },
        response,
      )
    end

    test "#handle resources/subscribe with custom handler calls the handler" do
      server = Server.new(
        name: "test_server",
        capabilities: { resources: { subscribe: true } },
      )

      received_params = nil
      server.resources_subscribe_handler do |params|
        received_params = params
        {}
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "resources/subscribe",
        params: { uri: "https://example.com/resource" },
      })

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: {},
        },
        response,
      )
      assert_equal "https://example.com/resource", received_params[:uri]
    end

    test "#handle resources/unsubscribe with custom handler calls the handler" do
      server = Server.new(
        name: "test_server",
        capabilities: { resources: { subscribe: true } },
      )

      received_params = nil
      server.resources_unsubscribe_handler do |params|
        received_params = params
        {}
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "resources/unsubscribe",
        params: { uri: "https://example.com/resource" },
      })

      assert_equal(
        {
          jsonrpc: "2.0",
          id: 2,
          result: {},
        },
        response,
      )
      assert_equal "https://example.com/resource", received_params[:uri]
    end

    test "#handle resources/subscribe without uri returns -32602" do
      server = Server.new(
        name: "test_server",
        capabilities: { resources: { subscribe: true } },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "resources/subscribe",
        params: {},
      })

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
      assert_includes response[:error][:data], "uri"
    end

    test "#handle resources/unsubscribe without uri returns -32602" do
      server = Server.new(
        name: "test_server",
        capabilities: { resources: { subscribe: true } },
      )

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "resources/unsubscribe",
        params: {},
      })

      assert_equal(-32602, response[:error][:code])
      assert_equal "Invalid params", response[:error][:message]
    end

    # Builds an initialized server that advertises the `resources.subscribe` capability.
    def subscription_server
      server = Server.new(name: "test_server", capabilities: { resources: { subscribe: true } })
      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })
      server
    end

    # Sends `method` (`resources/subscribe` or `resources/unsubscribe`) and returns the JSON-RPC result.
    def handle_subscription(server, method)
      server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: method,
        params: { uri: "https://example.com/resource" },
      })[:result]
    end

    test "#handle resources/subscribe passes a handler-returned _meta through to the result" do
      server = subscription_server
      server.resources_subscribe_handler { |_params| { _meta: { "acme.example/subscriptionId" => "sub-1" } } }

      result = handle_subscription(server, "resources/subscribe")

      assert_equal({ _meta: { "acme.example/subscriptionId" => "sub-1" } }, result)
    end

    test "#handle resources/unsubscribe passes a handler-returned _meta through to the result" do
      server = subscription_server
      server.resources_unsubscribe_handler { |_params| { _meta: { "acme.example/note" => "gone" } } }

      result = handle_subscription(server, "resources/unsubscribe")

      assert_equal({ _meta: { "acme.example/note" => "gone" } }, result)
    end

    test "#handle resources/subscribe drops a handler-returned field that is not _meta" do
      # The spec's result defines no member other than `_meta`, so a top-level field the handler adds is not
      # a subscription protocol; it stays out of the response.
      server = subscription_server
      server.resources_subscribe_handler { |_params| { subscriptionId: "sub-1" } }

      result = handle_subscription(server, "resources/subscribe")

      assert_equal({}, result)
    end

    test "#handle resources/subscribe accepts a string _meta key from the handler" do
      server = subscription_server
      server.resources_subscribe_handler { |_params| { "_meta" => { "k" => "v" } } }

      result = handle_subscription(server, "resources/subscribe")

      assert_equal({ _meta: { "k" => "v" } }, result)
    end

    test "#handle resources/subscribe ignores a handler-returned _meta that is not a hash" do
      server = subscription_server
      server.resources_subscribe_handler { |_params| { _meta: "not-a-hash" } }

      result = handle_subscription(server, "resources/subscribe")

      assert_equal({}, result)
    end

    test "#handle resources/subscribe keeps an empty result when the handler returns a non-hash" do
      server = subscription_server
      server.resources_subscribe_handler { |_params| nil }

      result = handle_subscription(server, "resources/subscribe")

      assert_equal({}, result)
    end

    test "#handle resources/subscribe without uri does not invoke a custom handler" do
      server = Server.new(
        name: "test_server",
        capabilities: { resources: { subscribe: true } },
      )

      handler_called = false
      server.resources_subscribe_handler do |_params|
        handler_called = true
        {}
      end

      server.handle({ jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params })
      server.handle({ jsonrpc: "2.0", method: "notifications/initialized" })

      response = server.handle({
        jsonrpc: "2.0",
        id: 2,
        method: "resources/subscribe",
        params: {},
      })

      assert_equal(-32602, response[:error][:code])
      refute handler_called
    end

    test "#subscribable_resource_uris reports a resources_subscribe_handler error and leaves its URI out" do
      reported = []
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, server_context) { reported << [e.message, server_context] }
      server = Server.new(name: "test_server", configuration: configuration)
      server.resources_subscribe_handler do |params|
        raise "denied" if params[:uri] == "file:///private.txt"
      end

      uris = server.subscribable_resource_uris(["file:///public.txt", "file:///private.txt"])

      assert_equal(["file:///public.txt"], uris)
      assert_equal([["denied", { request: { uri: "file:///private.txt" } }]], reported)
    end

    test "#subscribable_resource_uris calls the resources_subscribe_handler once per distinct URI and accepts any return value" do
      server = Server.new(name: "test_server")
      requested = []
      server.resources_subscribe_handler do |params|
        requested << params
        false
      end

      uris = server.subscribable_resource_uris(["file:///a.txt", "file:///a.txt"], meta: { trace: "t1" })

      assert_equal(["file:///a.txt"], uris)
      assert_equal([{ uri: "file:///a.txt", _meta: { trace: "t1" } }], requested)
    end

    test "#subscribable_resource_uris reports the original error of a RequestHandlerError" do
      reported = []
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, _server_context) { reported << e }
      server = Server.new(name: "test_server", configuration: configuration)
      original = ArgumentError.new("lookup failed")
      server.resources_subscribe_handler do |params|
        raise Server::RequestHandlerError.new("Forbidden", params, error_type: :invalid_params, original_error: original)
      end

      assert_empty(server.subscribable_resource_uris(["file:///a.txt"]))
      assert_equal([original], reported)
    end

    test "#subscribable_resource_uris reports a RequestHandlerError without an original error itself" do
      reported = []
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(e, _server_context) { reported << e }
      server = Server.new(name: "test_server", configuration: configuration)
      error = Server::RequestHandlerError.new("Forbidden", {}, error_type: :invalid_params)
      server.resources_subscribe_handler { |_params| raise error }

      assert_empty(server.subscribable_resource_uris(["file:///a.txt"]))
      assert_equal([error], reported)
    end

    test "#subscribable_resource_uris keeps an accepted URI after a denied one and accepts a nil return value" do
      server = Server.new(name: "test_server")
      server.resources_subscribe_handler do |params|
        raise "denied" if params[:uri] == "file:///denied.txt"

        nil
      end

      assert_equal(["file:///accepted.txt"], server.subscribable_resource_uris(["file:///denied.txt", "file:///accepted.txt"]))
    end

    test "#subscribable_resource_uris passes the envelope to the resources_subscribe_handler" do
      server = Server.new(name: "test_server")
      seen = nil
      server.resources_subscribe_handler do |_params, server_context:|
        seen = server_context.envelope
      end
      envelope = RequestEnvelope.new(protocol_version: "2026-07-28", client_info: { name: "c" }, client_capabilities: {}, log_level: nil)

      server.subscribable_resource_uris(["file:///a.txt"], envelope: envelope)

      assert_same(envelope, seen)
    end

    test "#subscribable_resource_uris keeps every URI with the default resources_subscribe_handler" do
      server = Server.new(name: "test_server")

      assert_equal(["file:///a.txt", "file:///b.txt"], server.subscribable_resource_uris(["file:///a.txt", "file:///b.txt"]))
    end

    test "tools/call with no args" do
      server = Server.new(tools: [@tool_with_no_args])

      response = server.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "tool_with_no_args",
          },
        },
      )

      assert_equal "2.0", response[:jsonrpc]
      assert_equal 1, response[:id]
      assert response[:result], "Expected result key in response"
      assert_equal "text", response[:result][:content][0][:type]
      assert_equal "OK", response[:result][:content][0][:content]
    end

    class TestTool < Tool
      tool_name "test_tool"
      description "a test tool for testing"
      input_schema({ properties: { message: { type: "string" } }, required: ["message"] })

      class << self
        def call(server_context: nil, **kwargs)
          Tool::Response.new([{ type: "text", content: "OK" }])
        end
      end
    end

    class TestToolWithAdditionalPropertiesSetToFalse < Tool
      tool_name "test_tool_with_additional_properties_set_to_false"
      description "a test tool with additionalProperties set to false for testing"
      input_schema({ properties: { message: { type: "string" } }, required: ["message"], additionalProperties: false })

      class << self
        def call(server_context: nil, **kwargs)
          Tool::Response.new([{ type: "text", content: "OK" }])
        end
      end
    end

    class ComplexTypesTool < Tool
      tool_name "complex_types_tool"
      description "a test tool with complex types"
      input_schema({
        properties: {
          numbers: { type: "array", items: { type: "number" } },
          strings: { type: "array", items: { type: "string" } },
          objects: {
            type: "array",
            items: {
              type: "object",
              properties: {
                name: { type: "string" },
              },
              required: ["name"],
            },
          },
        },
        required: ["numbers", "strings", "objects"],
      })

      class << self
        def call(numbers:, strings:, objects:, server_context: nil)
          Tool::Response.new([{ type: "text", content: "OK" }])
        end
      end
    end

    class JsonObjectValue
      def initialize(value)
        @value = value
      end

      def to_json(*args)
        @value.to_json(*args)
      end
    end

    test "server_context_with_meta uses accessor method, not ivar directly" do
      subclass = Class.new(Server) do
        def server_context
          { custom: "from_accessor" }
        end
      end

      server = subclass.new(name: "test", tools: [])

      received_context = nil
      server.define_tool(name: "ctx_tool") do |server_context:|
        received_context = server_context
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      request = {
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: { name: "ctx_tool", arguments: {} },
      }

      server.handle(request)
      assert_equal "from_accessor", received_context[:custom]
    end

    test "#handle tools/call passes W3C trace context _meta keys through to the handler" do
      # Per SEP-414, `traceparent`, `tracestate`, and `baggage` are reserved
      # un-prefixed `_meta` keys and must never be stripped by the SDK.
      server = Server.new(name: "trace_test", tools: [])
      received_context = nil
      server.define_tool(name: "trace_tool") do |server_context:|
        received_context = server_context
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: {
          name: "trace_tool",
          arguments: {},
          _meta: {
            traceparent: "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
            tracestate: "vendor=value",
            baggage: "userId=alice",
            progressToken: "token-1",
          },
        },
      })

      meta = received_context[:_meta]
      assert_equal "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01", meta[:traceparent]
      assert_equal "vendor=value", meta[:tracestate]
      assert_equal "userId=alice", meta[:baggage]
      assert_equal "token-1", meta[:progressToken]
    end

    test "#handle prompts/get passes W3C trace context _meta keys through to the handler" do
      server = Server.new(name: "trace_test", prompts: [])
      received_context = nil
      server.define_prompt(name: "trace_prompt", arguments: []) do |_args, server_context:|
        received_context = server_context
        Prompt::Result.new(
          description: "a prompt description",
          messages: [Prompt::Message.new(role: "user", content: Content::Text.new("a prompt message"))],
        )
      end

      server.handle({
        jsonrpc: "2.0",
        method: "prompts/get",
        id: 1,
        params: {
          name: "trace_prompt",
          arguments: {},
          _meta: {
            traceparent: "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
            tracestate: "vendor=value",
            baggage: "userId=alice",
          },
        },
      })

      meta = received_context[:_meta]
      MCP::TraceContext::META_KEYS.each do |key|
        assert meta.key?(key.to_sym), "expected _meta to retain #{key}"
      end
    end

    test "#handle refuses a _meta that is not an object with -32602 before any handler runs" do
      calls = 0
      server = Server.new(name: "meta_server", server_context: { user: "u" })
      # Reads `_meta` as the server context page shows (`dig`), which raises TypeError on a String or an Array.
      server.define_tool(name: "meta_reader") do |server_context:|
        calls += 1
        server_context.dig(:_meta, :key)
        Tool::Response.new([])
      end

      ["not-an-object", [], 42].each do |meta|
        [
          [server, { jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "meta_reader", _meta: meta } }],
          [server, { jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "meta_reader", "_meta" => meta } }],
          [server, { jsonrpc: "2.0", method: "tools/list", id: 1, params: { _meta: meta } }],
          [@server, { jsonrpc: "2.0", method: "prompts/get", id: 1, params: { name: "test_prompt", arguments: { test_argument: "x" }, _meta: meta } }],
        ].each do |target, request|
          response = target.handle(request)
          assert_equal(-32602, response[:error][:code], request.inspect)
          assert_equal "Invalid params: _meta must be an object", response[:error][:message]
        end
      end
      assert_equal 0, calls

      # `null` reads as absent and an object reaches the handler, where the documented `dig` works on both.
      assert_nil server.handle({ jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "meta_reader", _meta: nil } })[:error]
      assert_nil server.handle({ jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "meta_reader", _meta: { key: "v" } } })[:error]
      assert_equal 2, calls
    end

    test "#handle drops a notification whose _meta is not an object without running its handler" do
      calls = 0
      @server.define_custom_method(method_name: "custom/notify") { |_params| calls += 1 }

      assert_nil @server.handle({ jsonrpc: "2.0", method: "custom/notify", params: { _meta: "not-an-object" } })
      assert_equal 0, calls
      assert_nil @server.handle({ jsonrpc: "2.0", method: "custom/notify", params: { _meta: { key: "v" } } })
      assert_equal 1, calls
    end

    test "#handle keeps what a handler writes to server_context from later requests, whatever the request carries" do
      shared = Object.new
      configured = { app: "app", shared: shared }
      server = Server.new(name: "contextual", server_context: configured)
      seen = []
      server.define_tool(name: "writer") do |server_context:|
        seen << [server_context[:user], server_context[:app], server_context[:shared]]
        server_context[:user] = "alice"
        Tool::Response.new([])
      end
      server.define_prompt(name: "writer") do |_args, server_context:|
        seen << [server_context[:user], server_context[:app], server_context[:shared]]
        server_context[:user] = "alice"
        Prompt::Result.new(messages: [])
      end

      ["tools/call", "prompts/get"].product([{}, { _meta: { key: "v" } }], [1, 2]) do |method, meta, id|
        assert_nil server.handle({ jsonrpc: "2.0", method: method, id: id, params: { name: "writer", **meta } })[:error]
      end

      assert_equal [[nil, "app", shared]] * 8, seen
      assert_same configured, server.server_context
      assert_equal({ app: "app", shared: shared }, configured)
    end

    test "#handle keeps what a tools_list_handler writes to server_context from the tool it returns" do
      server = Server.new(name: "contextual", server_context: {})
      seen = []
      tool = Tool.define(name: "reader") do |server_context:|
        seen << server_context[:tenant]
        Tool::Response.new([])
      end
      server.tools_list_handler do |_params, server_context:|
        server_context[:tenant] = "acme"
        [tool]
      end

      assert_nil server.handle({ jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "reader" } })[:error]
      assert_equal [nil], seen
    end

    test "#handle gives handlers an empty Hash context when no server_context is configured" do
      server = Server.new(name: "bare")
      seen = nil
      server.define_tool(name: "reader") do |server_context:|
        seen = [server_context[:user], server_context.dig(:_meta, :key)]
        server_context[:user] = "alice"
        Tool::Response.new([])
      end

      2.times do |id|
        assert_nil server.handle({ jsonrpc: "2.0", method: "tools/call", id: id, params: { name: "reader" } })[:error]
        assert_equal [nil, nil], seen
      end
      assert_nil server.handle({ jsonrpc: "2.0", method: "tools/call", id: 2, params: { name: "reader", _meta: { key: "v" } } })[:error]
      assert_equal [nil, "v"], seen
    end

    test "#handle gives handlers a server_context that is not a Hash itself" do
      context = Struct.new(:count).new(0)
      server = Server.new(name: "custom", server_context: context)
      server.define_tool(name: "counter") do |server_context:|
        server_context.count += 1
        Tool::Response.new([])
      end

      2.times do |id|
        assert_nil server.handle({ jsonrpc: "2.0", method: "tools/call", id: id, params: { name: "counter" } })[:error]
      end

      assert_equal 2, context.count
    end

    test "#handle tools/call mirrors non-object structuredContent when content is omitted or nil" do
      # Per SEP-2106, `structuredContent` may be any JSON value. Older clients may only read `content`,
      # so the server adds a serialized fallback when the tool provided no content blocks.
      server = Server.new(name: "structured_test", tools: [])
      server.define_tool(name: "nil_content_tool") do
        Tool::Response.new(nil, structured_content: [1, 2])
      end
      server.define_tool(name: "omitted_content_tool") do
        Tool::Response.new(structured_content: [1, 2])
      end

      ["nil_content_tool", "omitted_content_tool"].each_with_index do |tool_name, index|
        response = server.handle({
          jsonrpc: "2.0",
          method: "tools/call",
          id: index + 1,
          params: { name: tool_name, arguments: {} },
        })

        assert_equal [1, 2], response.dig(:result, :structuredContent)
        assert_equal [{ type: "text", text: "[1,2]" }], response.dig(:result, :content)
      end
    end

    test "#handle_json tools/call returns explicit null and mirrors it only when content was not supplied" do
      server = Server.new(configuration: Configuration.new(validate_tool_call_results: true))
      text = [{ type: "text", text: "custom" }]
      cases = {
        "omitted" => [Tool::Response.new(structured_content: nil), [{ type: "text", text: "null" }]],
        "nil_content" => [Tool::Response.new(nil, structured_content: nil), [{ type: "text", text: "null" }]],
        "empty" => [Tool::Response.new([], structured_content: nil), []],
        "text" => [Tool::Response.new(text, structured_content: nil), text],
      }
      cases.each do |name, (response, expected_content)|
        server.define_tool(name: name, output_schema: { type: "null" }) { response }
        request = modern_request("tools/call", { name: name })
        result = JSON.parse(server.handle_json(request.to_json), symbolize_names: true).fetch(:result)

        assert_nil result.fetch(:structuredContent), name
        assert_equal expected_content, result.fetch(:content), name
      end
    end

    test "#handle tools/call requires a structured result even when the output schema accepts null" do
      server = Server.new(configuration: Configuration.new(validate_tool_call_results: true))
      server.define_tool(name: "missing", output_schema: { type: "null" }) { Tool::Response.new }

      response = server.handle(modern_request("tools/call", { name: "missing" }))

      assert_equal(-32603, response.dig(:error, :code))
    end

    test "#handle tools/call keeps null structured content off the legacy wire" do
      server = Server.new
      server.define_tool(name: "legacy") { Tool::Response.new(structured_content: nil) }
      request = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "legacy" } }

      result = JSON.parse(server.handle_json(request.to_json), symbolize_names: true).fetch(:result)

      refute result.key?(:structuredContent)
      assert_empty result.fetch(:content)
    end

    test "#handle tools/call does not overwrite explicit content when structuredContent is non-object" do
      server = Server.new(name: "structured_test", tools: [])
      server.define_tool(name: "array_tool") do
        Tool::Response.new([{ type: "text", text: "two items" }], structured_content: [1, 2])
      end

      response = server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: { name: "array_tool", arguments: {} },
      })

      assert_equal [{ type: "text", text: "two items" }], response.dig(:result, :content)
    end

    test "#handle tools/call leaves object structuredContent without a text fallback" do
      server = Server.new(name: "structured_test", tools: [])
      server.define_tool(name: "object_tool") do
        Tool::Response.new(nil, structured_content: { answer: 42 })
      end

      response = server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: { name: "object_tool", arguments: {} },
      })

      assert_equal({ answer: 42 }, response.dig(:result, :structuredContent))
      assert_empty response.dig(:result, :content)
    end

    test "#handle tools/call recognizes object-like structuredContent by its JSON shape" do
      structured_content = JsonObjectValue.new(answer: 42)
      server = Server.new(name: "structured_test", tools: [])
      server.define_tool(name: "object_tool") do
        Tool::Response.new(nil, structured_content: structured_content)
      end

      response = server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: { name: "object_tool", arguments: {} },
      })

      assert_equal structured_content, response.dig(:result, :structuredContent)
      assert_empty response.dig(:result, :content)
    end

    test "#handle tools/call preserves explicit empty content for non-object structuredContent" do
      server = Server.new(name: "structured_test", tools: [])
      server.define_tool(name: "array_tool") do
        Tool::Response.new([], structured_content: [1, 2])
      end

      response = server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: { name: "array_tool", arguments: {} },
      })

      assert_equal [1, 2], response.dig(:result, :structuredContent)
      assert_empty response.dig(:result, :content)
    end

    test "#handle tools/call preserves explicit empty content for object-like structuredContent" do
      structured_content = JsonObjectValue.new(answer: 42)

      server = Server.new(name: "structured_test", tools: [])
      server.define_tool(name: "object_tool") do
        Tool::Response.new([], structured_content: structured_content)
      end

      response = server.handle({
        jsonrpc: "2.0",
        method: "tools/call",
        id: 1,
        params: { name: "object_tool", arguments: {} },
      })

      assert_equal structured_content, response.dig(:result, :structuredContent)
      assert_empty response.dig(:result, :content)
    end

    test "list results carry ttlMs and cacheScope when ttl_ms is configured" do
      # SEP-2549 cache hints. The unset cacheScope fills as "private", the side that cannot
      # leak a user-dependent result through a shared cache, matching the TypeScript and
      # Python SDK defaults (the spec names no default scope).
      server = Server.new(name: "ttl_test", ttl_ms: 5000)

      ["tools/list", "prompts/list", "resources/list", "resources/templates/list"].each_with_index do |method, index|
        result = server.handle({ jsonrpc: "2.0", method: method, id: index + 1 })[:result]

        assert_equal 5000, result[:ttlMs], "#{method} missing ttlMs"
        assert_equal "private", result[:cacheScope], "#{method} missing cacheScope"
      end
    end

    test "resources/read carries cache hints when cache_scope is configured" do
      # The ttlMs default is 0 (do not cache), the only universally safe value.
      server = Server.new(name: "ttl_test", cache_scope: "private")

      result = server.handle({
        jsonrpc: "2.0",
        method: "resources/read",
        id: 1,
        params: { uri: "file:///x" },
      })[:result]

      assert_equal 0, result[:ttlMs]
      assert_equal "private", result[:cacheScope]
    end

    test "results omit cache hints when ttl_ms and cache_scope are not configured" do
      # Wire-format regression: opt-in emission keeps default output unchanged.
      list_result = @server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 })[:result]
      read_result = @server.handle({
        jsonrpc: "2.0",
        method: "resources/read",
        id: 2,
        params: { uri: "file:///x" },
      })[:result]

      refute list_result.key?(:ttlMs)
      refute list_result.key?(:cacheScope)
      refute read_result.key?(:ttlMs)
      refute read_result.key?(:cacheScope)
    end

    test "cache hints appear alongside nextCursor when paginating" do
      tool_a = Tool.define(name: "tool_a", description: "Tool A")
      tool_b = Tool.define(name: "tool_b", description: "Tool B")
      server = Server.new(name: "ttl_test", tools: [tool_a, tool_b], page_size: 1, ttl_ms: 1000, cache_scope: "private")

      result = server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 })[:result]

      assert_not_nil result[:nextCursor]
      assert_equal 1000, result[:ttlMs]
      assert_equal "private", result[:cacheScope]
    end

    test "a resources_read_handler can override the server-level cache hints per result" do
      server = Server.new(name: "ttl_test", ttl_ms: 5000)
      server.resources_read_handler do |params|
        { contents: [{ uri: params[:uri], mimeType: "text/plain", text: "hi" }], ttlMs: 60_000 }
      end

      result = server.handle({
        jsonrpc: "2.0",
        method: "resources/read",
        id: 1,
        params: { uri: "file:///x" },
      })[:result]

      assert_equal 60_000, result[:ttlMs]
      assert_equal "private", result[:cacheScope]
      assert_equal [{ uri: "file:///x", mimeType: "text/plain", text: "hi" }], result[:contents]
    end

    test "string-keyed resource read results retain their contents and cache overrides" do
      server = Server.new(name: "ttl_test", ttl_ms: 5000)
      contents = [{ "uri" => "file:///x", "text" => "hi" }]
      result = { "contents" => contents, "ttlMs" => 60_000, "cacheScope" => "public", "_meta" => { "example/tag" => "v1" } }
      server.resources_read_handler { |_params| result }
      params = { uri: "file:///x" }
      requests = [
        { jsonrpc: "2.0", id: 1, method: Methods::RESOURCES_READ, params: params },
        modern_request(Methods::RESOURCES_READ, params),
      ]

      requests.each do |request|
        response = JSON.parse(server.handle_json(request.to_json)).fetch("result")
        assert_equal(contents, response.fetch("contents"))
        assert_equal(60_000, response.fetch("ttlMs"))
        assert_equal("public", response.fetch("cacheScope"))
        assert_equal(result["_meta"], response.fetch("_meta"))
      end
    end

    test "contents a resources_read_handler built are not marked public by the scope of the server" do
      server = Server.new(name: "ttl_test", cache_scope: "public", ttl_ms: 5000, server_context: { user: "alice" })
      server.resources_read_handler do |params, server_context:|
        [{ uri: params[:uri], text: "profile of #{server_context[:user]}" }]
      end

      result = read_resource_result(server, "user://profile")

      assert_equal "private", result[:cacheScope]
      assert_equal 5000, result[:ttlMs]
    end

    test "a resources_read_handler that states a scope in a full result keeps it" do
      server = Server.new(name: "ttl_test", cache_scope: "public")
      contents = [{ uri: "file:///x", text: "the same for everyone" }]
      results = [{ contents: contents, cacheScope: "public" }, { "contents" => contents, "cacheScope" => "public" }, { contents: contents }]
      server.resources_read_handler { |_params| results.shift }

      assert_equal "public", read_resource_result(server, "file:///x")[:cacheScope]
      assert_equal "public", read_resource_result(server, "file:///x")[:cacheScope]
      assert_equal "private", read_resource_result(server, "file:///x")[:cacheScope]
    end

    test "contents of a class-based resource are marked public only when they take no server_context" do
      shared = Resource.define(uri: "file:///shared", name: "shared") { Resource::TextContents.new(uri: "file:///shared", mime_type: "text/plain", text: "x") }
      per_caller = Resource.define(uri: "user://profile", name: "profile") do |server_context:|
        Resource::TextContents.new(uri: "user://profile", mime_type: "text/plain", text: "profile of #{server_context[:user]}")
      end
      shared_template = ResourceTemplate.define(uri_template: "doc://{id}", name: "doc") do |id:|
        Resource::TextContents.new(uri: "doc://#{id}", mime_type: "text/plain", text: id)
      end
      per_caller_template = ResourceTemplate.define(uri_template: "note://{id}", name: "note") do |id:, server_context:|
        Resource::TextContents.new(uri: "note://#{id}", mime_type: "text/plain", text: "#{id} of #{server_context[:user]}")
      end
      server = Server.new(
        name: "ttl_test",
        cache_scope: "public",
        resources: [shared, per_caller],
        resource_templates: [shared_template, per_caller_template],
        server_context: { user: "alice" },
      )

      assert_equal "public", read_resource_result(server, "file:///shared")[:cacheScope]
      assert_equal "public", read_resource_result(server, "doc://1")[:cacheScope]
      profile = read_resource_result(server, "user://profile")
      assert_equal "private", profile[:cacheScope]
      assert_equal [{ uri: "user://profile", mimeType: "text/plain", text: "profile of alice" }], profile[:contents]
      assert_equal "private", read_resource_result(server, "note://1")[:cacheScope]
    end

    test "a full result that states only ttlMs is not marked public either" do
      server = Server.new(name: "ttl_test", cache_scope: "public", ttl_ms: 5000)
      server.resources_read_handler { |params| { contents: [{ uri: params[:uri], text: "hi" }], ttlMs: 10 } }

      result = read_resource_result(server, "file:///x")

      assert_equal "private", result[:cacheScope]
      assert_equal 10, result[:ttlMs]
    end

    test "a contents that takes any keyword is treated as taking server_context" do
      resource = Resource.define(uri: "user://profile", name: "profile") do |**options|
        Resource::TextContents.new(uri: "user://profile", mime_type: "text/plain", text: options.keys.join(","))
      end
      server = Server.new(name: "ttl_test", cache_scope: "public", resources: [resource])

      result = read_resource_result(server, "user://profile")

      assert_equal "private", result[:cacheScope]
      assert_equal [{ uri: "user://profile", mimeType: "text/plain", text: "server_context" }], result[:contents]
    end

    test "modern resources/read results follow the same rule for contents built for the request" do
      shared = Resource.define(uri: "file:///shared", name: "shared") do
        Resource::TextContents.new(uri: "file:///shared", mime_type: "text/plain", text: "x")
      end
      registry = Server.new(name: "ttl_test", cache_scope: "public", resources: [shared])
      handled = Server.new(name: "ttl_test", cache_scope: "public")
      handled.resources_read_handler { |params| [{ uri: params[:uri], text: "hi" }] }

      assert_equal "public", registry.handle(modern_request(Methods::RESOURCES_READ, { uri: "file:///shared" }))[:result][:cacheScope]
      result = handled.handle(modern_request(Methods::RESOURCES_READ, { uri: "file:///x" }))[:result]
      assert_equal "complete", result[:resultType]
      assert_equal "private", result[:cacheScope]
      assert_equal [{ uri: "file:///x", text: "hi" }], result[:contents]
    end

    test "contents built for the request keep the scope of a server that is not public" do
      server = Server.new(name: "ttl_test", cache_scope: "private")
      server.resources_read_handler { |params| [{ uri: params[:uri], text: "hi" }] }
      unconfigured = Server.new(name: "ttl_test")
      unconfigured.resources_read_handler { |params| [{ uri: params[:uri], text: "hi" }] }

      assert_equal "private", read_resource_result(server, "file:///x")[:cacheScope]
      refute read_resource_result(unconfigured, "file:///x").key?(:cacheScope)
    end

    test "ttl_ms and cache_scope writers reject invalid values" do
      assert_raises(ArgumentError) { Server.new(name: "ttl_test", ttl_ms: -1) }
      assert_raises(ArgumentError) { Server.new(name: "ttl_test", ttl_ms: 1.5) }
      assert_raises(ArgumentError) { Server.new(name: "ttl_test", cache_scope: "internal") }
    end

    test "#handle tools/list returns paginated results when page_size is set" do
      tool_a = Tool.define(name: "tool_a", title: "Tool A", description: "Tool A")
      tool_b = Tool.define(name: "tool_b", title: "Tool B", description: "Tool B")
      tool_c = Tool.define(name: "tool_c", title: "Tool C", description: "Tool C")

      server = Server.new(
        name: "pagination_test",
        tools: [tool_a, tool_b, tool_c],
        page_size: 2,
      )

      first_request = { jsonrpc: "2.0", method: "tools/list", id: 1 }
      first_response = server.handle(first_request)
      first_result = first_response[:result]

      assert_equal 2, first_result[:tools].size
      assert_equal "tool_a", first_result[:tools][0][:name]
      assert_equal "tool_b", first_result[:tools][1][:name]
      assert_not_nil first_result[:nextCursor]

      second_request = { jsonrpc: "2.0", method: "tools/list", id: 2, params: { cursor: first_result[:nextCursor] } }
      second_response = server.handle(second_request)
      second_result = second_response[:result]

      assert_equal 1, second_result[:tools].size
      assert_equal "tool_c", second_result[:tools][0][:name]
      # Final page omits the nextCursor key entirely (not just sets it to nil).
      refute second_result.key?(:nextCursor)
    end

    test "a tool named with a Symbol is called by its String name" do
      server = Server.new(name: "test_server")
      server.define_tool(name: :add) { Tool::Response.new([{ type: "text", text: "added" }]) }

      response = server.handle({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "add" } })
      assert_equal("added", response.dig(:result, :content, 0, :text))
    end

    test "a tool named with a Symbol is called by its String name when tools_list_handler returns it" do
      tool = Tool.define(name: :add) { Tool::Response.new([{ type: "text", text: "added" }]) }
      server = Server.new(name: "test_server")
      server.tools_list_handler { [tool] }

      response = server.handle({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "add" } })
      assert_equal("added", response.dig(:result, :content, 0, :text))
    end

    test "a tool named with a Symbol duplicates a tool named with the same String" do
      tools = [:add, "add"].map { |name| Tool.define(name: name) { Tool::Response.new([]) } }

      assert_raises(ToolNotUnique) { Server.new(name: "test_server", tools: tools) }
    end

    test "a prompt named with a Symbol is served by its String name" do
      server = Server.new(name: "test_server")
      server.define_prompt(name: :greet) { Prompt::Result.new(description: "Hello", messages: []) }

      response = server.handle({ jsonrpc: "2.0", id: 1, method: "prompts/get", params: { name: "greet" } })
      assert_equal("Hello", response.dig(:result, :description))
    end

    test "#tools_list_handler replaces the advertised tool collection" do
      other = Tool.define(name: "other_tool", title: "Other", description: "Other")
      @server.tools_list_handler { |_params| [other] }

      response = @server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 })

      assert_equal(["other_tool"], response[:result][:tools].map { |tool| tool[:name] })
    end

    test "#tools_list_handler receives server_context when it opts in" do
      public_tool = Tool.define(name: "public_tool", title: "Public", description: "Public")
      admin_tool = Tool.define(name: "admin_tool", title: "Admin", description: "Admin")
      @server.tools_list_handler do |_params, server_context:|
        server_context[:admin] ? [public_tool, admin_tool] : [public_tool]
      end

      @server.server_context = { admin: false }
      member = @server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 })
      @server.server_context = { admin: true }
      admin = @server.handle({ jsonrpc: "2.0", method: "tools/list", id: 2 })

      assert_equal(["public_tool"], member[:result][:tools].map { |tool| tool[:name] })
      assert_equal(["public_tool", "admin_tool"], admin[:result][:tools].map { |tool| tool[:name] })
    end

    test "#tools_list_handler paginates and stamps cache hints on the returned collection" do
      first = Tool.define(name: "first_tool", title: "First", description: "First")
      second = Tool.define(name: "second_tool", title: "Second", description: "Second")
      server = Server.new(name: "tools_list_handler_test", tools: [], page_size: 1, ttl_ms: 60_000)
      server.tools_list_handler { |_params| [first, second] }

      response = server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 })

      assert_equal(["first_tool"], response[:result][:tools].map { |tool| tool[:name] })
      assert_equal("1", response[:result][:nextCursor])
      assert_equal(60_000, response[:result][:ttlMs])
    end

    test "#tools_list_handler answers per caller, so its result is never marked for shared caches" do
      public_tool = Tool.define(name: "public_tool", title: "Public", description: "Public")
      admin_tool = Tool.define(name: "admin_tool", title: "Admin", description: "Admin")
      server = Server.new(name: "tools_list_handler_test", tools: [public_tool], page_size: 1, ttl_ms: 60_000, cache_scope: "public")

      # The registered tools are the same for every caller and keep the scope the server was configured with.
      assert_equal("public", server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 }).dig(:result, :cacheScope))

      server.tools_list_handler do |_params, server_context:|
        server_context[:admin] ? [public_tool, admin_tool] : [public_tool]
      end
      server.server_context = { admin: true }

      [
        [{ jsonrpc: "2.0", method: "tools/list", id: 1 }, "public_tool"],
        [{ jsonrpc: "2.0", method: "tools/list", id: 2, params: { cursor: "1" } }, "admin_tool"],
        [modern_request("tools/list", {}), "public_tool"],
        [modern_request("tools/list", { cursor: "1" }), "admin_tool"],
      ].each do |request, listed|
        result = server.handle(request)[:result]

        assert_equal([listed], result[:tools].map { |tool| tool[:name] })
        assert_equal("private", result[:cacheScope], "the page listing #{listed}")
        assert_equal(60_000, result[:ttlMs])
      end
    end

    test "#tools_list_handler refuses a tools/call for a registered tool it leaves out" do
      hidden = Tool.define(name: "hidden_tool", title: "Hidden", description: "Hidden") do
        Tool::Response.new([{ type: "text", text: "ran" }])
      end
      server = Server.new(name: "tools_list_handler_test", tools: [hidden])
      server.tools_list_handler { |_params| [] }

      response = server.handle({ jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "hidden_tool", arguments: {} } })

      assert_nil(response[:result])
      assert_equal(-32602, response[:error][:code])
      assert_includes(response[:error][:data], "Tool not found: hidden_tool")
    end

    test "#tools_list_handler lets tools/call run a tool that is not registered on the server" do
      unregistered = Tool.define(name: "unregistered_tool", title: "Unregistered", description: "Unregistered") do
        Tool::Response.new([{ type: "text", text: "ran" }])
      end
      server = Server.new(name: "tools_list_handler_test", tools: [])
      server.tools_list_handler { |_params| [unregistered] }

      response = server.handle({ jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "unregistered_tool", arguments: {} } })

      assert_equal("ran", response[:result][:content][0][:text])
    end

    test "#tools_list_handler receives server_context on tools/call when it opts in" do
      admin_tool = Tool.define(name: "admin_tool", title: "Admin", description: "Admin") do
        Tool::Response.new([{ type: "text", text: "ran" }])
      end
      @server.tools_list_handler do |_params, server_context:|
        server_context[:admin] ? [admin_tool] : []
      end
      request = { jsonrpc: "2.0", method: "tools/call", id: 1, params: { name: "admin_tool", arguments: {} } }

      @server.server_context = { admin: false }
      member = @server.handle(request)
      @server.server_context = { admin: true }
      admin = @server.handle(request)

      assert_equal(-32602, member[:error][:code])
      assert_equal("ran", admin[:result][:content][0][:text])
    end

    test "#handle tools/list returns all tools when page_size is not set" do
      response = @server.handle({ jsonrpc: "2.0", method: "tools/list", id: 1 })
      result = response[:result]

      assert_kind_of Array, result[:tools]
      assert_nil result[:nextCursor]
    end

    test "#handle tools/list returns error for invalid cursor" do
      server = Server.new(name: "pagination_test", tools: [@tool], page_size: 1)

      request = { jsonrpc: "2.0", method: "tools/list", id: 1, params: { cursor: "!!!invalid!!!" } }
      response = server.handle(request)

      assert_not_nil response[:error]
      assert_equal(-32602, response[:error][:code])
    end

    test "#handle prompts/list returns paginated results when page_size is set" do
      prompt_a = Prompt.define(name: "prompt_a", title: "Prompt A", description: "A") { Prompt::Result.new(description: "A", messages: []) }
      prompt_b = Prompt.define(name: "prompt_b", title: "Prompt B", description: "B") { Prompt::Result.new(description: "B", messages: []) }

      server = Server.new(name: "pagination_test", prompts: [prompt_a, prompt_b], page_size: 1)

      first_response = server.handle({ jsonrpc: "2.0", method: "prompts/list", id: 1 })
      first_result = first_response[:result]

      assert_equal 1, first_result[:prompts].size
      assert_equal "prompt_a", first_result[:prompts][0][:name]
      assert_not_nil first_result[:nextCursor]

      second_response = server.handle({ jsonrpc: "2.0", method: "prompts/list", id: 2, params: { cursor: first_result[:nextCursor] } })
      second_result = second_response[:result]

      assert_equal 1, second_result[:prompts].size
      assert_equal "prompt_b", second_result[:prompts][0][:name]
      assert_nil second_result[:nextCursor]
    end

    test "#handle resources/list returns paginated results when page_size is set" do
      resource_a = Resource.new(uri: "https://a.invalid", name: "a", description: "A", mime_type: "text/plain")
      resource_b = Resource.new(uri: "https://b.invalid", name: "b", description: "B", mime_type: "text/plain")

      server = Server.new(name: "pagination_test", resources: [resource_a, resource_b], page_size: 1)

      first_response = server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })
      first_result = first_response[:result]

      assert_equal 1, first_result[:resources].size
      assert_equal "a", first_result[:resources][0][:name]
      assert_not_nil first_result[:nextCursor]

      second_response = server.handle({ jsonrpc: "2.0", method: "resources/list", id: 2, params: { cursor: first_result[:nextCursor] } })
      second_result = second_response[:result]

      assert_equal 1, second_result[:resources].size
      assert_equal "b", second_result[:resources][0][:name]
      assert_nil second_result[:nextCursor]
    end

    test "Server.new raises ArgumentError when page_size is zero" do
      assert_raises(ArgumentError) do
        Server.new(name: "test", page_size: 0)
      end
    end

    test "Server.new raises ArgumentError when page_size is negative" do
      assert_raises(ArgumentError) do
        Server.new(name: "test", page_size: -1)
      end
    end

    test "Server.new raises ArgumentError when page_size is non-Integer" do
      assert_raises(ArgumentError) do
        Server.new(name: "test", page_size: "10")
      end
    end

    test "page_size= raises ArgumentError for invalid values" do
      server = Server.new(name: "test")

      assert_raises(ArgumentError) { server.page_size = 0 }
      assert_raises(ArgumentError) { server.page_size = -1 }
      assert_raises(ArgumentError) { server.page_size = "5" }

      server.page_size = nil
      server.page_size = 10
      assert_equal 10, server.page_size
    end

    test "#handle tools/list returns -32602 for non-Hash params" do
      server = Server.new(name: "test", tools: [@tool], page_size: 1)

      request = { jsonrpc: "2.0", method: "tools/list", id: 1, params: [1, 2, 3] }
      response = server.handle(request)

      assert_not_nil response[:error]
      assert_equal(-32602, response[:error][:code])
    end

    test "#handle_json list methods reject a false cursor" do
      server = Server.new(name: "test", tools: [@tool], prompts: [@prompt], page_size: 1)

      ["tools/list", "prompts/list"].each do |method|
        request = { jsonrpc: "2.0", method: method, id: 1, params: { cursor: false } }
        response = JSON.parse(server.handle_json(request.to_json))
        assert_equal(-32602, response.dig("error", "code"), method)
      end
    end

    test "#handle_json tools/list returns -32602 for numeric cursor (spec requires string)" do
      server = Server.new(name: "test", tools: [@tool], page_size: 1)

      request_json = '{"jsonrpc":"2.0","method":"tools/list","id":1,"params":{"cursor":0}}'
      response = JSON.parse(server.handle_json(request_json), symbolize_names: true)

      assert_not_nil response[:error]
      assert_equal(-32602, response[:error][:code])
    end

    test "#handle resources/templates/list returns paginated results when page_size is set" do
      template_a = ResourceTemplate.new(uri_template: "https://a.invalid/{id}", name: "a", description: "A", mime_type: "text/plain")
      template_b = ResourceTemplate.new(uri_template: "https://b.invalid/{id}", name: "b", description: "B", mime_type: "text/plain")

      server = Server.new(name: "pagination_test", resource_templates: [template_a, template_b], page_size: 1)

      first_response = server.handle({ jsonrpc: "2.0", method: "resources/templates/list", id: 1 })
      first_result = first_response[:result]

      assert_equal 1, first_result[:resourceTemplates].size
      assert_equal "a", first_result[:resourceTemplates][0][:name]
      assert_not_nil first_result[:nextCursor]

      second_response = server.handle({ jsonrpc: "2.0", method: "resources/templates/list", id: 2, params: { cursor: first_result[:nextCursor] } })
      second_result = second_response[:result]

      assert_equal 1, second_result[:resourceTemplates].size
      assert_equal "b", second_result[:resourceTemplates][0][:name]
      assert_nil second_result[:nextCursor]
    end

    test "an MCP Apps server advertises the extension and serves ui:// templates" do
      # SEP-1865: the extension rides the SEP-2133 `capabilities.extensions` machinery,
      # UI templates are ordinary resources, and tools link to them via `_meta.ui.resourceUri`.
      dashboard = Apps.ui_resource(uri: "ui://weather/dashboard", name: "weather_dashboard")
      capabilities = Server::Capabilities.new
      capabilities.support_tools
      capabilities.support_resources
      capabilities.support_extensions(Apps.capability)
      server = Server.new(name: "apps_test", capabilities: capabilities, resources: [dashboard])
      server.define_tool(
        name: "get_weather",
        meta: Apps.tool_meta(resource_uri: "ui://weather/dashboard"),
      ) do
        Tool::Response.new([{ type: "text", text: "Sunny" }])
      end

      server.resources_read_handler do |params|
        [{ uri: params[:uri], mimeType: Apps::RESOURCE_MIME_TYPE, text: "<html>dashboard</html>" }]
      end

      init_response = server.handle({
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: {
          protocolVersion: "2025-11-25",
          clientInfo: { name: "host", version: "1.0" },
          capabilities: { extensions: Apps.capability },
        },
      })

      tools_response = server.handle({
        jsonrpc: "2.0",
        method: "tools/list",
        id: 2,
      })

      read_response = server.handle({
        jsonrpc: "2.0",
        method: "resources/read",
        id: 3,
        params: { uri: "ui://weather/dashboard" },
      })

      assert_equal(
        { mimeTypes: [Apps::RESOURCE_MIME_TYPE] },
        init_response.dig(:result, :capabilities, :extensions, Apps::EXTENSION_ID),
      )
      tool_entry = tools_response.dig(:result, :tools, 0)

      assert_equal "ui://weather/dashboard", tool_entry.dig(:_meta, :ui, :resourceUri)
      assert_equal "<html>dashboard</html>", read_response.dig(:result, :contents, 0, :text)
      # The server can gate the text-only fallback on the client's declaration.
      assert Apps.client_supports?(server.client_capabilities)
    end

    test "an MCP Apps tool falls back to text for clients without the extension" do
      capabilities = Server::Capabilities.new
      capabilities.support_extensions(Apps.capability)
      server = Server.new(name: "apps_test", capabilities: capabilities)

      server.handle({
        jsonrpc: "2.0",
        method: "initialize",
        id: 1,
        params: {
          protocolVersion: "2025-11-25",
          clientInfo: { name: "plain_client", version: "1.0" },
          capabilities: {},
        },
      })

      refute Apps.client_supports?(server.client_capabilities)
    end

    test "an MCP Apps HTML resource is listed and served with its _meta.ui without a read handler" do
      capabilities = Server::Capabilities.new
      capabilities.support_resources
      capabilities.support_extensions(Apps.capability)
      template = Apps.html_resource(
        uri: "ui://weather-server/dashboard",
        name: "weather_dashboard",
        html: "<!DOCTYPE html><html><body>Weather</body></html>",
        csp: { connect_domains: ["https://api.example.com"] },
        permissions: [:geolocation],
        prefers_border: true,
      )
      server = Server.new(name: "apps_test", capabilities: capabilities, resources: [template])
      ui_meta = {
        ui: {
          csp: { connectDomains: ["https://api.example.com"] },
          permissions: { geolocation: {} },
          prefersBorder: true,
        },
      }

      listed = server.handle({ jsonrpc: "2.0", method: "resources/list", id: 1 })
      read = server.handle({
        jsonrpc: "2.0",
        method: "resources/read",
        id: 2,
        params: { uri: "ui://weather-server/dashboard" },
      })

      assert_equal(
        [{ uri: "ui://weather-server/dashboard", name: "weather_dashboard", mimeType: Apps::RESOURCE_MIME_TYPE, _meta: ui_meta }],
        listed.dig(:result, :resources),
      )
      assert_equal(
        [
          {
            uri: "ui://weather-server/dashboard",
            mimeType: Apps::RESOURCE_MIME_TYPE,
            text: "<!DOCTYPE html><html><body>Weather</body></html>",
            _meta: ui_meta,
          },
        ],
        read.dig(:result, :contents),
      )
      # The wire form is what a host parses: camelCase members and empty permission objects.
      assert_equal(
        { "ui" => { "csp" => { "connectDomains" => ["https://api.example.com"] }, "permissions" => { "geolocation" => {} }, "prefersBorder" => true } },
        JSON.parse(JSON.generate(read)).dig("result", "contents", 0, "_meta"),
      )
    end

    # SEP-2322 makes `resultType` REQUIRED on every result of a 2026-07-28 server;
    # `"complete"` is the standard shape, and legacy results stay unstamped.
    test "modern results carry resultType complete" do
      server = Server.new(name: "result_type_test", tools: [result_type_tool])

      # Every method here has to be one the modern lifecycle still has. `ping` does not qualify:
      # SEP-2575 removed it, so a modern request naming it is answered with -32601, not a stamped result.
      [
        modern_request(Methods::TOOLS_LIST, {}),
        modern_request(Methods::PROMPTS_LIST, {}),
        modern_request(Methods::TOOLS_CALL, { name: "result_type_tool", arguments: {} }),
      ].each do |request|
        response = server.handle(request)
        assert_equal "complete", response.dig(:result, :resultType), "expected stamp for #{request[:method]}"
      end
    end

    test "legacy results carry no resultType" do
      server = Server.new(name: "result_type_test", tools: [result_type_tool])

      [
        { jsonrpc: "2.0", method: Methods::TOOLS_LIST, id: 1 },
        { jsonrpc: "2.0", method: Methods::PING, id: 2 },
        { jsonrpc: "2.0", method: Methods::TOOLS_CALL, id: 3, params: { name: "result_type_tool", arguments: {} } },
      ].each do |request|
        response = server.handle(request)
        refute response[:result].key?(:resultType), "expected no stamp for #{request[:method]}"
      end
    end

    test "results after a counter-offered modern initialize carry no resultType" do
      # The scenario from issue #512: a client asking `initialize` for 2026-07-28 lands on
      # 2025-11-25, where `resultType` does not exist, so its absence is the correct shape
      # (clients MUST read an absent `resultType` as "complete" on that revision).
      server = Server.new(name: "result_type_test", tools: [result_type_tool])
      session = ServerSession.new(server: server, transport: mock)

      init_response = server.handle(
        { jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params(protocolVersion: "2026-07-28") },
        session: session,
      )
      response = server.handle({ jsonrpc: "2.0", method: Methods::TOOLS_LIST, id: 2 }, session: session)

      assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, init_response.dig(:result, :protocolVersion)
      refute response[:result].key?(:resultType)
    end

    test "server/discover carries resultType complete" do
      server = Server.new(name: "result_type_test", tools: [result_type_tool])

      response = server.handle({ jsonrpc: "2.0", method: Methods::SERVER_DISCOVER, id: 1 })

      assert_equal "complete", response.dig(:result, :resultType)
    end

    # SEP-2549 makes the `ttlMs`/`cacheScope` cache hints REQUIRED on cacheable results at 2026-07-28;
    # unset hints get the spec defaults, and stable protocol versions keep the opt-in emission.
    test "modern cacheable results carry the default cache hints" do
      server = Server.new(name: "cache_hints_test", tools: [result_type_tool])

      response = server.handle(modern_request(Methods::TOOLS_LIST, {}))

      assert_equal 0, response.dig(:result, :ttlMs)
      assert_equal "private", response.dig(:result, :cacheScope)
    end

    test "modern non-cacheable results carry no cache hints" do
      server = Server.new(name: "cache_hints_test", tools: [result_type_tool])

      # `tools/call` is the non-cacheable example here: the spec types `CallToolResult` as a plain `Result`,
      # while the results it types as `CacheableResult` are the discover, list, and read families.
      # `ping` cannot stand in for it - SEP-2575 removed that method, so a modern request naming it is refused.
      response = server.handle(modern_request(Methods::TOOLS_CALL, { name: "result_type_tool", arguments: {} }))

      refute response[:result].key?(:ttlMs)
      refute response[:result].key?(:cacheScope)
    end

    test "configured cache hints win over the modern defaults" do
      server = Server.new(name: "cache_hints_test", tools: [result_type_tool], ttl_ms: 5000, cache_scope: "private")

      response = server.handle(modern_request(Methods::TOOLS_LIST, {}))

      assert_equal 5000, response.dig(:result, :ttlMs)
      assert_equal "private", response.dig(:result, :cacheScope)
    end

    test "modern resources/read results carry the default cache hints" do
      server = Server.new(name: "cache_hints_test")
      server.resources_read_handler do |params|
        [{ uri: params[:uri], mimeType: "text/plain", text: "hi" }]
      end

      response = server.handle(modern_request(Methods::RESOURCES_READ, { uri: "file:///x" }))

      assert_equal 0, response.dig(:result, :ttlMs)
      assert_equal "private", response.dig(:result, :cacheScope)
    end

    test "legacy cacheable results keep the opt-in cache hint emission" do
      server = Server.new(name: "cache_hints_test", tools: [result_type_tool])

      response = server.handle({ jsonrpc: "2.0", method: Methods::TOOLS_LIST, id: 1 })

      refute response[:result].key?(:ttlMs)
      refute response[:result].key?(:cacheScope)
    end

    test "handle threads auth_info to tool handlers and the Hash context" do
      observed = {}
      server = Server.new(name: "auth_test_server", server_context: { user: "u1" })
      server.define_tool(name: "auth_echo") do |server_context:|
        observed[:auth_info] = server_context.auth_info
        observed[:context_key] = server_context[:auth_info]
        Tool::Response.new([{ type: "text", text: "ok" }])
      end
      access_token = Server::OAuth::AccessToken.new(token: "abc", subject: "alice")

      request = {
        jsonrpc: "2.0",
        method: Methods::TOOLS_CALL,
        id: 1,
        params: { name: "auth_echo", arguments: {} },
      }
      response = server.handle(request, auth_info: access_token)

      assert response[:result]
      assert_same access_token, observed[:auth_info]
      assert_same access_token, observed[:context_key]
    end

    test "handle leaves the Hash context untouched when no auth_info is given" do
      observed = {}
      server = Server.new(name: "auth_test_server", server_context: { user: "u1" })
      server.define_tool(name: "auth_echo") do |server_context:|
        observed[:auth_info] = server_context.auth_info
        observed[:context_key] = server_context[:auth_info]
        Tool::Response.new([{ type: "text", text: "ok" }])
      end

      request = {
        jsonrpc: "2.0",
        method: Methods::TOOLS_CALL,
        id: 1,
        params: { name: "auth_echo", arguments: {} },
      }
      response = server.handle(request)

      assert response[:result]
      assert_nil observed[:auth_info]
      assert_nil observed[:context_key]
    end

    test "ServerSession#handle forwards auth_info alongside a positional request" do
      observed = {}
      server = Server.new(name: "auth_test_server")
      server.define_tool(name: "auth_echo") do |server_context:|
        observed[:auth_info] = server_context.auth_info
        Tool::Response.new([{ type: "text", text: "ok" }])
      end
      session = ServerSession.new(server: server, transport: mock)
      access_token = Server::OAuth::AccessToken.new(token: "abc", subject: "alice")

      request = {
        jsonrpc: "2.0",
        method: Methods::TOOLS_CALL,
        id: 1,
        params: { name: "auth_echo", arguments: {} },
      }
      response = session.handle(request, auth_info: access_token)

      assert response[:result]
      assert_same access_token, observed[:auth_info]
    end

    test "ServerSession#handle does not trust an auth_info key splatted from a request body" do
      observed = { called: false }
      server = Server.new(name: "auth_test_server")
      server.define_tool(name: "auth_echo") do |server_context:|
        observed[:called] = true
        observed[:auth_info] = server_context.auth_info
        Tool::Response.new([{ type: "text", text: "ok" }])
      end
      session = ServerSession.new(server: server, transport: mock)

      # An embedder splatting attacker-authored JSON (`session.handle(**parsed_body)`) must not let
      # a top-level `auth_info` member become a verified credential.
      response = session.handle(
        jsonrpc: "2.0",
        method: Methods::TOOLS_CALL,
        id: 1,
        params: { name: "auth_echo", arguments: {} },
        auth_info: { subject: "forged" },
      )

      assert response[:result]
      assert observed[:called]
      assert_nil observed[:auth_info]
    end

    private

    def read_resource_result(server, uri)
      server.handle(read_resource_request(uri))[:result]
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

    def result_type_tool
      @result_type_tool ||= Tool.define(name: "result_type_tool") do |**|
        Tool::Response.new([{ type: "text", text: "ok" }])
      end
    end
  end
end
