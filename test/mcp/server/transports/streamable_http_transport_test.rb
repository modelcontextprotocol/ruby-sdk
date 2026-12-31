# frozen_string_literal: true

require "test_helper"
require "rack"

module MCP
  class Server
    module Transports
      class StreamableHTTPTransportTest < ActiveSupport::TestCase
        include InitializeParamsTestHelper

        # A stream that buffers writes and remains readable after close.
        class TestStream
          def initialize
            @buffer = "".dup
            @closed = false
          end

          def write(data)
            raise IOError, "closed stream" if @closed

            @buffer << data
          end

          def flush
          end

          def close
            @closed = true
          end

          def string
            @buffer
          end
        end

        # A stream whose `close` blocks until released, as a socket close can while it flushes to a stalled peer.
        # Pushes to `closing` once its close has started.
        class StalledCloseStream < TestStream
          attr_reader :closing, :release

          def initialize
            super
            @closing = Queue.new
            @release = Queue.new
          end

          def close
            @closing << true
            @release.pop
            super
          end
        end

        setup do
          @server = Server.new(
            name: "test_server",
            tools: [],
            prompts: [],
            resources: [],
          )
          # Disable the listen keepalive by default so opening a listen stream in a test does not
          # spawn a background timer thread; the keepalive is exercised by its own dedicated tests.
          @transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil)
        end

        teardown do
          @transport.close
        end

        test "handles POST request with valid JSON-RPC message" do
          # First create a session
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Now make the ping request with the session ID
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "123" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]

          io = StringIO.new
          response[2].call(io)
          body = JSON.parse(io.string.match(/^data: (.+)$/)[1])
          assert_equal "2.0", body["jsonrpc"]
          assert_equal "123", body["id"]
          assert_equal({}, body["result"])
        end

        test "response header names are lowercase as required by the Rack 3 spec" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init" }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          delete_request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          parse_error_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            "invalid json",
          )

          responses = {
            initialize: init_response,
            get_sse: @transport.handle_request(get_request),
            delete: @transport.handle_request(delete_request),
            parse_error: @transport.handle_request(parse_error_request),
          }

          responses.each do |name, (_status, headers, _body)|
            headers.each_key do |key|
              assert_equal key.downcase, key, "#{name} response header `#{key}` must be lowercase"
            end
          end
        end

        test "id-bearing notification message is rejected with Method not found" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "notifications/cancelled", id: "123" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]

          io = StringIO.new
          response[2].call(io)
          body = JSON.parse(io.string.match(/^data: (.+)$/)[1])

          assert_equal "123", body["id"]
          refute body.key?("result")
          assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, body["error"]["code"]
        end

        test "a request whose id is null is answered with Invalid Request instead of being run unanswered" do
          calls = 0
          @server.define_tool(name: "count") do
            calls += 1
            Tool::Response.new([{ type: "text", text: "ok" }])
          end
          session_id = initialize_test_session

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: nil, method: "tools/call", params: { name: "count", arguments: {} } }.to_json,
          )
          response = @transport.handle_request(request)

          assert_equal 200, response[0]
          io = StringIO.new
          response[2].call(io)
          body = JSON.parse(io.string.match(/^data: (.+)$/)[1])
          assert_nil body["id"]
          assert_equal(-32600, body["error"]["code"])
          assert_equal 0, calls
        end

        test "modern POST answers a request whose id is null with 400 and -32600" do
          calls = 0
          @server.define_tool(name: "count") do
            calls += 1
            Tool::Response.new([{ type: "text", text: "ok" }])
          end
          body = JSON.parse(modern_body("tools/call", { name: "count", arguments: {} }))
          body["id"] = nil

          response = @transport.handle_request(modern_rack_request(body.to_json, headers: { "HTTP_MCP_NAME" => "count" }))

          assert_equal 400, response[0]
          assert_equal(-32600, JSON.parse(response[2][0]).dig("error", "code"))
          assert_equal 0, calls
        end

        test "a ping sent without an id is acknowledged with no response" do
          session_id = initialize_test_session

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "ping" }.to_json,
          )
          response = @transport.handle_request(request)

          assert_equal 202, response[0]
          assert_equal [], response[2]
        end

        test "a tools/call sent without an id is acknowledged without being run" do
          calls = 0
          @server.define_tool(name: "count") do
            calls += 1
            Tool::Response.new([{ type: "text", text: "ok" }])
          end
          session_id = initialize_test_session

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "tools/call", params: { name: "count", arguments: {} } }.to_json,
          )
          response = @transport.handle_request(request)

          assert_equal 202, response[0]
          assert_equal 0, calls
        end

        test "handles POST request with invalid JSON" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            "invalid json",
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::PARSE_ERROR, body["error"]["code"]
          assert_equal "Parse error: Invalid JSON", body["error"]["message"]
        end

        test "handles POST request whose JSON key is not valid UTF-8 as a parse error" do
          # `JSON.parse` with `symbolize_names` raises `EncodingError` for such a key, which the rescue
          # turned into a 500 with an exception report.
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            "{\"jsonrpc\":\"2.0\",\"id\":\"init\",\"method\":\"initialize\",\"k\xFF\":1}".b,
          )

          response = @transport.handle_request(request)

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal JsonRpcHandler::ErrorCode::PARSE_ERROR, body["error"]["code"]
          assert_equal "Parse error: Invalid JSON", body["error"]["message"]
        end

        test "POST request with JSON array body returns 400" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            [{ jsonrpc: "2.0", method: "tools/list", id: "list" }].to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]

          body = JSON.parse(response[2][0])
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_match(/single request object/i, body["error"]["message"])
        end

        test "POST request with non-object JSON body returns 400" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            "\"foo\"",
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]

          body = JSON.parse(response[2][0])
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_match(/single request object/i, body["error"]["message"])
        end

        test "handles POST request with initialize method" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "application/json", response[1]["content-type"]
          assert response[1]["mcp-session-id"]

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          assert_equal "123", body["id"]
          assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, body["result"]["protocolVersion"]
        end

        test "a refusal echoes the integer id 0 of the request" do
          session_id = initialize_test_session

          response = @transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "initialize", id: 0, params: initialize_params }.to_json,
          ))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal 0, body["id"]
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
        end

        test "rejects duplicate initialize with existing Mcp-Session-Id and preserves session" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "first", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]
          assert session_id

          duplicate_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "initialize", id: "second", params: initialize_params }.to_json,
          )
          duplicate_response = @transport.handle_request(duplicate_request)

          assert_equal 400, duplicate_response[0]
          body = JSON.parse(duplicate_response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          assert_equal "second", body["id"]
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_match(/already initialized/i, body["error"]["message"])

          # Original session should still be usable.
          ping_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "ping", id: "ping-1" }.to_json,
          )
          ping_response = @transport.handle_request(ping_request)
          assert_equal 200, ping_response[0]
        end

        test "a duplicate initialize whose id is not valid UTF-8 is refused with no id" do
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, _context) { reported << error }
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "first", params: initialize_params }.to_json,
          )
          session_id = @transport.handle_request(init_request)[1]["mcp-session-id"]
          duplicate = { jsonrpc: "2.0", method: "initialize", id: "second", params: initialize_params }.to_json
            .b.sub('"second"', "\"a\xFF\"".b)

          response = @transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            duplicate,
          ))

          assert_equal 400, response[0]
          parsed = JSON.parse(response[2][0])
          refute parsed.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed["error"]["code"]
          assert_empty reported
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "a request whose method name is not valid UTF-8 is refused with -32600 on the legacy path" do
          # Dispatched as sent, the name reached the Method not found error, whose `data` could not be written
          # as JSON, so the request was answered `-32603` Internal error instead of refused.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "first", params: initialize_params }.to_json,
          )
          session_id = @transport.handle_request(init_request)[1]["mcp-session-id"]
          body = { jsonrpc: "2.0", method: "PLACEHOLDER", id: "m1" }.to_json.b.sub("PLACEHOLDER", "no\xFFpe".b)

          response = @transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            body,
          ))

          assert_equal 200, response[0]
          io = StringIO.new
          response[2].call(io)
          parsed = JSON.parse(io.string.match(/^data: (.+)$/)[1])
          assert_equal "m1", parsed["id"]
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed["error"]["code"]
        end

        test "rejects initialize with stale Mcp-Session-Id with 404" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => "unknown-session" },
            { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 404, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_equal "Session not found", body["error"]["message"]
        end

        test "rejects duplicate initialize against an idle-expired session with 404 and evicts it" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.05)
          begin
            init_request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json" },
              { jsonrpc: "2.0", method: "initialize", id: "first", params: initialize_params }.to_json,
            )
            init_response = transport.handle_request(init_request)
            session_id = init_response[1]["mcp-session-id"]
            assert(session_id)

            sleep(0.1)

            duplicate_request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
              { jsonrpc: "2.0", method: "initialize", id: "second", params: initialize_params }.to_json,
            )
            duplicate_response = transport.handle_request(duplicate_request)

            assert_equal(404, duplicate_response[0])
            body = JSON.parse(duplicate_response[2][0])
            assert_equal("Session not found", body["error"]["message"])

            refute(transport.send(:session_exists?, session_id), "expired session must be evicted")
          ensure
            transport.close
          end
        end

        test "evicts session and omits Mcp-Session-Id when initialize fails" do
          # An `initialize` whose JSON-RPC envelope is rejected (e.g. wrong `jsonrpc` version)
          # never reaches `Server#init`, so `mark_initialized!` is never called. The transport
          # must drop the registered-but-uninitialized session to keep retries clean.
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "1.0", method: "initialize", id: "broken" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          refute response[1].key?("mcp-session-id"), "no session id should leak from a failed init"

          body = JSON.parse(response[2][0])
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_equal({}, @transport.instance_variable_get(:@sessions))
        end

        test "acks an initialize sent without an id and retains no session" do
          # `initialize` framed as a notification (no id) produces no JSON-RPC response.
          # The transport must not put nil in the Rack body or retain the orphaned session.
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize" }.to_json,
          )

          response = @transport.handle_request(request)

          assert_equal 202, response[0]
          refute response[1].key?("mcp-session-id"), "no session id should leak from an id-less init"
          assert_equal [], response[2]
          assert_equal({}, @transport.instance_variable_get(:@sessions))
        end

        test "rejects non-Hash JSON-RPC body with HTTP 400 and -32600" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            [{ jsonrpc: "2.0", method: "initialize", id: "batched", params: initialize_params }].to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_match(/single request object/i, body["error"]["message"])
        end

        test "handles GET request with valid session ID" do
          # First create a session with initialize
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Then try to connect with GET
          request = create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
            },
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
          assert response[2].is_a?(Proc) # The body should be a Proc for streaming
        end

        test "handles POST request as SSE even when GET SSE stream is closed" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect with SSE then close it
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)
          sleep(0.1)
          io.close

          # POST request should still return SSE response via POST response stream
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
        end

        test "handles POST request as SSE even when GET SSE stream has EPIPE" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect GET SSE with a broken pipe
          reader, writer = IO.pipe
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(writer) if response[2].is_a?(Proc)
          sleep(0.1)
          reader.close

          # POST request should still return SSE response via POST response stream
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "789" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal(200, response[0])
          assert_equal("text/event-stream", response[1]["content-type"])
        ensure
          begin
            writer.close
          rescue StandardError
            nil
          end
        end

        test "handles POST request as SSE even when GET SSE stream has ECONNRESET" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect GET SSE with a mock that raises ECONNRESET
          mock_stream = Object.new
          mock_stream.define_singleton_method(:write) { |_data| raise Errno::ECONNRESET }
          mock_stream.define_singleton_method(:close) {}
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(mock_stream) if response[2].is_a?(Proc)
          sleep(0.1)

          # POST request should still return SSE response via POST response stream
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "789" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
        end

        test "handles GET request with missing session ID" do
          request = create_rack_request(
            "GET",
            "/",
            {},
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_equal "Missing session ID", body["error"]["message"]
        end

        test "rejects POST request without session ID in stateful mode" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "Missing session ID", body["error"]["message"]
        end

        test "rejects notification without session ID in stateful mode" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "notifications/initialized" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "Missing session ID", body["error"]["message"]
        end

        test "rejects notification with an unknown session ID in stateful mode" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => "does-not-exist" },
            { jsonrpc: "2.0", method: "notifications/initialized" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 404, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "Session not found", body["error"]["message"]
        end

        test "accepts a notification carrying a live session ID in stateful mode" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = @transport.handle_request(init_request)[1]["mcp-session-id"]

          notification = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "notifications/initialized" }.to_json,
          )

          response = @transport.handle_request(notification)
          assert_equal 202, response[0]
        end

        test "rejects response without session ID in stateful mode" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", id: "1", result: {} }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "Missing session ID", body["error"]["message"]
        end

        test "allows POST request without session ID in stateless mode" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          )

          response = stateless_transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "initialize on a stateless transport advertises no listChanged or subscribe flags" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true, serve_subscriptions_listen: false)
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params }.to_json,
          )

          response = stateless_transport.handle_request(request)

          assert_equal 200, response[0]
          initialize_capabilities = JSON.parse(response[2][0]).dig("result", "capabilities")
          assert_equal({ "tools" => {}, "prompts" => {}, "resources" => {}, "logging" => {} }, initialize_capabilities)

          # The same server describes itself the same way to a modern client.
          discover = stateless_transport.handle_request(modern_rack_request(modern_body("server/discover", {})))
          assert_equal initialize_capabilities, JSON.parse(discover[2][0]).dig("result", "capabilities")
        ensure
          stateless_transport.close
        end

        test "initialize on a stateful transport keeps the listChanged flags" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)

          assert_equal 200, response[0]
          assert_equal({ "listChanged" => true }, JSON.parse(response[2][0]).dig("result", "capabilities", "tools"))
        end

        test "initialize on a stateless transport serving subscriptions/listen leaves the flags to server/discover" do
          # Listen streams deliver the notifications in stateless mode too, so the modern lifecycle keeps the flags
          # the handshake lifecycle cannot honor.
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params }.to_json,
          )

          response = stateless_transport.handle_request(request)

          assert_equal 200, response[0]
          assert_equal({}, JSON.parse(response[2][0]).dig("result", "capabilities", "tools"))

          discover = stateless_transport.handle_request(modern_rack_request(modern_body("server/discover", {})))
          assert_equal({ "listChanged" => true }, JSON.parse(discover[2][0]).dig("result", "capabilities", "tools"))
        ensure
          stateless_transport.close
        end

        test "initialize on a stateful transport without subscriptions/listen keeps the flags server/discover strips" do
          transport = StreamableHTTPTransport.new(@server, serve_subscriptions_listen: false)
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params }.to_json,
          )

          response = transport.handle_request(request)

          assert_equal 200, response[0]
          assert_equal({ "listChanged" => true }, JSON.parse(response[2][0]).dig("result", "capabilities", "tools"))

          discover = transport.handle_request(modern_rack_request(modern_body("server/discover", {})))
          assert_equal({}, JSON.parse(discover[2][0]).dig("result", "capabilities", "tools"))
        ensure
          transport.close
        end

        test "allows server/discover POST without session ID in stateful mode" do
          # Per SEP-2575, `server/discover` is sessionless capability discovery and is exempt
          # from the session requirement, like `initialize`.
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "server/discover", id: "1" }.to_json,
          )

          response = @transport.handle_request(request)

          assert_equal 200, response[0]
          body = JSON.parse(response[2][0])
          assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, body.dig("result", "supportedVersions")
          refute response[1].key?("mcp-session-id")
        end

        test "allows server/discover POST without session ID in stateless mode" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "server/discover", id: "1" }.to_json,
          )

          response = stateless_transport.handle_request(request)

          assert_equal 200, response[0]
          body = JSON.parse(response[2][0])
          assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, body.dig("result", "supportedVersions")
        end

        test "rejects duplicate SSE connection with 409" do
          # Create a session
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Simulate an active SSE stream by storing a stream object in the session
          mock_stream = StringIO.new
          @transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = mock_stream

          # Attempt a second GET request for the same session
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )

          response = @transport.handle_request(get_request)
          assert_equal 409, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_equal "Conflict: Only one SSE stream is allowed per session", body["error"]["message"]
        end

        test "store_stream_for_session does not overwrite existing stream (TOCTOU guard)" do
          # Create a session
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Establish stream A
          stream_a = StringIO.new
          @transport.send(:store_stream_for_session, session_id, stream_a)
          assert_equal stream_a, @transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream]

          # Attempt to store stream B (simulating a racing request)
          stream_b = StringIO.new
          @transport.send(:store_stream_for_session, session_id, stream_b)

          # Stream A should still be the active stream
          assert_equal stream_a, @transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream]

          # Stream B should have been closed
          assert stream_b.closed?
        end

        test "store_stream_for_session closes a refused stream outside the mutex" do
          session_id = initialize_test_session
          @transport.send(:store_stream_for_session, session_id, StringIO.new)

          mutex = @transport.instance_variable_get(:@mutex)
          closed_outside_mutex = false
          refused = Object.new
          refused.define_singleton_method(:close) do
            if mutex.try_lock
              closed_outside_mutex = true
              mutex.unlock
            end
          end

          assert_nil @transport.send(:store_stream_for_session, session_id, refused)
          assert closed_outside_mutex, "the refused stream was closed while the mutex was held"
        end

        test "store_stream_for_session swallows an error from closing a refused stream" do
          session_id = initialize_test_session
          @transport.send(:store_stream_for_session, session_id, StringIO.new)

          failing = Object.new
          failing.define_singleton_method(:close) { raise IOError, "already closed by the peer" }

          assert_nil @transport.send(:store_stream_for_session, session_id, failing)
          assert_equal 200, @transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "ping", id: "ping-1" }.to_json,
          ))[0]
        end

        test "store_stream_for_session closes the stream outside the mutex when the session is gone" do
          # The session was removed between the GET's checks and its body running, so there is nothing to attach to.
          mutex = @transport.instance_variable_get(:@mutex)
          closed_outside_mutex = false
          orphan = Object.new
          orphan.define_singleton_method(:close) do
            if mutex.try_lock
              closed_outside_mutex = true
              mutex.unlock
            end
          end

          assert_nil @transport.send(:store_stream_for_session, "no-such-session", orphan)
          assert closed_outside_mutex, "the orphaned stream was closed while the mutex was held"
        end

        test "handles GET request with invalid session ID" do
          request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => "invalid_id" },
          )

          response = @transport.handle_request(request)
          assert_equal 404, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "Session not found", body["error"]["message"]
        end

        test "handles POST request with invalid session ID" do
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => "invalid_id",
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 404, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "Session not found", body["error"]["message"]
        end

        test "handles DELETE request with valid session ID" do
          # First create a session with initialize
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Then try to delete it
          request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert body["success"]
        end

        test "handles DELETE request with invalid session ID" do
          request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => "invalid_id" },
          )

          response = @transport.handle_request(request)
          assert_equal 404, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "Session not found", body["error"]["message"]
        end

        test "POST returns 404 after session is deleted" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          delete_request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          @transport.handle_request(delete_request)

          post_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )
          response = @transport.handle_request(post_request)
          assert_equal 404, response[0]

          body = JSON.parse(response[2][0])
          assert_equal "Session not found", body["error"]["message"]
        end

        test "DELETE returns 404 after session is already deleted" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          first_delete = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(first_delete)
          assert_equal 200, response[0]

          second_delete = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(second_delete)
          assert_equal 404, response[0]

          body = JSON.parse(response[2][0])
          assert_equal "Session not found", body["error"]["message"]
        end

        test "handles DELETE request with missing session ID" do
          request = create_rack_request(
            "DELETE",
            "/",
            {},
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "Missing session ID", body["error"]["message"]
        end

        test "closes transport and cleans up session" do
          # First create a session with initialize
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Then connect with GET
          io = StringIO.new
          request = create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
            },
          )
          response = @transport.handle_request(request)
          # Call the body proc with our StringIO
          response[2].call(io) if response[2].is_a?(Proc)

          # Give the background thread a moment to set up
          sleep(0.01)

          # Verify session exists before closing
          assert @transport.instance_variable_get(:@sessions).key?(session_id)

          # Close the transport without session context (closes all sessions)
          @transport.close

          # Verify session was cleaned up
          assert_equal({}, @transport.instance_variable_get(:@sessions))
        end

        test "cleanup_session_unsafe closes request_streams" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Simulate multiple request_streams being set on the session.
          closed = []
          2.times do |i|
            mock_stream = Object.new
            mock_stream.define_singleton_method(:close) { closed << i }
            thread = Thread.new {}
            thread.join
            @transport.instance_variable_get(:@sessions)[session_id][:post_request_streams] ||= {}
            @transport.instance_variable_get(:@sessions)[session_id][:post_request_streams][thread] = mock_stream
          end

          delete_request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          @transport.handle_request(delete_request)

          assert_equal [0, 1], closed.sort
          assert_empty @transport.instance_variable_get(:@sessions)
        end

        test "broadcast notification skips sessions without GET SSE stream" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          @transport.handle_request(init_request)

          # No GET SSE stream connected, only request_streams.
          # Pass **{} to prevent Ruby 2.7 from converting the Hash to keyword arguments.
          result = @transport.send_notification("test/notify", { message: "hello" }, **{})

          assert_equal 0, result
        end

        test "sends notification to correct session with multiple active sessions" do
          # Create first session
          init_request1 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response1 = @transport.handle_request(init_request1)
          session_id1 = init_response1[1]["mcp-session-id"]

          # Create second session
          init_request2 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "456", params: initialize_params }.to_json,
          )
          init_response2 = @transport.handle_request(init_request2)
          session_id2 = init_response2[1]["mcp-session-id"]

          # Connect first session with GET
          io1 = StringIO.new
          get_request1 = create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id1,
            },
          )
          response1 = @transport.handle_request(get_request1)
          response1[2].call(io1) if response1[2].is_a?(Proc)

          # Connect second session with GET
          io2 = StringIO.new
          get_request2 = create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id2,
            },
          )
          response2 = @transport.handle_request(get_request2)
          response2[2].call(io2) if response2[2].is_a?(Proc)

          # Give the streams time to be fully set up
          sleep(0.2)

          # Verify sessions are set up
          assert @transport.instance_variable_get(:@sessions).key?(session_id1), "Session 1 not found in @sessions"
          assert @transport.instance_variable_get(:@sessions).key?(session_id2), "Session 2 not found in @sessions"

          # Test that notifications go to the correct session based on the request context
          # First, make a request as session 1
          request_as_session1 = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id1,
            },
            { jsonrpc: "2.0", method: "ping", id: "789" }.to_json,
          )

          # Monkey-patch handle_json on the server to send a notification when called
          original_handle_json = @server.method(:handle_json)
          transport = @transport # Capture the transport in a local variable
          @server.define_singleton_method(:handle_json) do |request, **kwargs|
            result = original_handle_json.call(request, **kwargs)
            # Send notification while still in request context - broadcast to all sessions
            transport.send_notification("test_notification", { session: "current" }, **{})
            result
          end

          # Handle request from session 1 (execute SSE proc)
          response1 = @transport.handle_request(request_as_session1)
          response1[2].call(StringIO.new) if response1[2].is_a?(Proc)

          # Make a request as session 2
          request_as_session2 = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id2,
            },
            { jsonrpc: "2.0", method: "ping", id: "890" }.to_json,
          )

          # Handle request from session 2 (execute SSE proc)
          response2_post = @transport.handle_request(request_as_session2)
          response2_post[2].call(StringIO.new) if response2_post[2].is_a?(Proc)

          # Broadcast notifications are sent to GET SSE streams (no related_request_id)
          io1.rewind
          output1 = io1.read
          assert_equal 2, output1.scan(/data: {"jsonrpc":"2.0","method":"test_notification","params":{"session":"current"}}/).count

          io2.rewind
          output2 = io2.read
          assert_equal 2, output2.scan(/data: {"jsonrpc":"2.0","method":"test_notification","params":{"session":"current"}}/).count
        end

        test "send_notification to specific session" do
          # Create and initialize a session
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect with SSE
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          # Give the stream time to set up
          sleep(0.1)

          # Send notification to specific session
          result = @transport.send_notification("test_notification", { message: "Hello" }, session_id: session_id)

          assert result

          # Check the notification was received
          io.rewind
          output = io.read
          assert_includes output,
            "data: {\"jsonrpc\":\"2.0\",\"method\":\"test_notification\",\"params\":{\"message\":\"Hello\"}}"
        end

        test "send_notification broadcasts to all sessions when no session_id" do
          # Create two sessions
          init_request1 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response1 = @transport.handle_request(init_request1)
          session_id1 = init_response1[1]["mcp-session-id"]

          init_request2 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "456", params: initialize_params }.to_json,
          )
          init_response2 = @transport.handle_request(init_request2)
          session_id2 = init_response2[1]["mcp-session-id"]

          # Connect both sessions with SSE
          io1 = StringIO.new
          get_request1 = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id1 },
          )
          response1 = @transport.handle_request(get_request1)
          response1[2].call(io1) if response1[2].is_a?(Proc)

          io2 = StringIO.new
          get_request2 = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id2 },
          )
          response2 = @transport.handle_request(get_request2)
          response2[2].call(io2) if response2[2].is_a?(Proc)

          # Give the streams time to set up
          sleep(0.1)

          # Broadcast notification to all sessions
          sent_count = @transport.send_notification("broadcast", { message: "Hello everyone" }, **{})

          assert_equal 2, sent_count

          # Check both sessions received the notification
          io1.rewind
          output1 = io1.read
          assert_includes output1,
            "data: {\"jsonrpc\":\"2.0\",\"method\":\"broadcast\",\"params\":{\"message\":\"Hello everyone\"}}"

          io2.rewind
          output2 = io2.read
          assert_includes output2,
            "data: {\"jsonrpc\":\"2.0\",\"method\":\"broadcast\",\"params\":{\"message\":\"Hello everyone\"}}"
        end

        test "send_notification returns false for non-existent session" do
          result = @transport.send_notification("test", { message: "test" }, session_id: "non_existent")
          refute result
        end

        test "send_notification handles closed streams gracefully" do
          # Create and initialize a session
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect with SSE
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          # Give the stream time to set up
          sleep(0.1)

          # Close the stream
          io.close

          # Try to send notification
          result = @transport.send_notification("test", { message: "test" }, session_id: session_id)

          # Should return false and clean up the session
          refute result

          # Verify session was cleaned up
          assert_not @transport.instance_variable_get(:@sessions).key?(session_id)
        end

        test "send_notification handles Errno::ECONNRESET gracefully" do
          # Create and initialize a session.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Use a mock stream that raises Errno::ECONNRESET on write.
          mock_stream = Object.new
          mock_stream.define_singleton_method(:write) { |_data| raise Errno::ECONNRESET }
          mock_stream.define_singleton_method(:close) {}

          # Connect with SSE using the mock stream.
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(mock_stream) if response[2].is_a?(Proc)

          # Give the stream time to set up.
          sleep(0.1)

          # Try to send notification - should handle ECONNRESET without raising.
          result = @transport.send_notification("test", { message: "test" }, session_id: session_id)

          # Should return false and clean up the session.
          refute result

          # Verify session was cleaned up.
          assert_not @transport.instance_variable_get(:@sessions).key?(session_id)
        end

        test "send_notification closes stream outside mutex on write error" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Use a mock stream that verifies mutex is NOT held during close.
          mutex = @transport.instance_variable_get(:@mutex)
          closed_outside_mutex = false
          mock_stream = Object.new
          mock_stream.define_singleton_method(:write) { |_data| raise Errno::EPIPE }
          mock_stream.define_singleton_method(:close) do
            if mutex.try_lock
              closed_outside_mutex = true
              mutex.unlock
            end
          end

          @transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = mock_stream

          result = @transport.send_notification("test", { message: "test" }, session_id: session_id)

          refute result
          assert closed_outside_mutex, "Stream should be closed outside the mutex"
          assert_not @transport.instance_variable_get(:@sessions).key?(session_id)
        end

        test "send_notification on broken request_stream removes only that stream, not the session" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect GET SSE.
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)
          sleep(0.1)

          # Simulate a broken request_stream.
          broken_stream = Object.new
          broken_stream.define_singleton_method(:write) { |_data| raise Errno::EPIPE }
          broken_stream.define_singleton_method(:close) {}
          related_id = "req-1"
          @transport.instance_variable_get(:@sessions)[session_id][:post_request_streams] = { related_id => broken_stream }

          result = @transport.send_notification("test", { msg: "hello" }, session_id: session_id, related_request_id: related_id)

          refute result
          # Session should still exist.
          assert @transport.instance_variable_get(:@sessions).key?(session_id)
          # The broken request_stream should be removed.
          refute @transport.instance_variable_get(:@sessions)[session_id][:post_request_streams].key?(related_id)
          # GET SSE stream should still be intact.
          assert @transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream]
        end

        test "active_stream does not fall back to GET SSE when related_request_id is given but request_stream is missing" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect GET SSE.
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)
          sleep(0.1)

          # Send notification with a related_request_id that has no matching request_stream.
          result = @transport.send_notification(
            "test/notify",
            { message: "should not arrive" },
            session_id: session_id,
            related_request_id: "nonexistent-request-id",
          )

          # Should return false because no matching request_stream exists.
          refute result

          # Session should still exist (not cleaned up).
          assert @transport.instance_variable_get(:@sessions).key?(session_id)

          # GET SSE stream should NOT have received the notification.
          io.rewind
          refute_includes io.read, "should not arrive"
        end

        test "send_notification broadcast continues when one session raises Errno::ECONNRESET" do
          # Create two sessions.
          init_request1 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params }.to_json,
          )
          init_response1 = @transport.handle_request(init_request1)
          session_id1 = init_response1[1]["mcp-session-id"]

          init_request2 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "2", params: initialize_params }.to_json,
          )
          init_response2 = @transport.handle_request(init_request2)
          session_id2 = init_response2[1]["mcp-session-id"]

          # Session 1: mock stream that raises ECONNRESET.
          broken_stream = Object.new
          broken_stream.define_singleton_method(:write) { |_data| raise Errno::ECONNRESET }
          broken_stream.define_singleton_method(:close) {}

          get_request1 = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id1 },
          )
          response1 = @transport.handle_request(get_request1)
          response1[2].call(broken_stream) if response1[2].is_a?(Proc)

          # Session 2: healthy stream.
          healthy_stream = StringIO.new
          get_request2 = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id2 },
          )
          response2 = @transport.handle_request(get_request2)
          response2[2].call(healthy_stream) if response2[2].is_a?(Proc)

          # Give the streams time to set up.
          sleep(0.1)

          # Broadcast notification - should not abort despite ECONNRESET from session 1.
          sent_count = @transport.send_notification("test", { message: "hello" }, **{})

          # Session 2 should have received the notification.
          assert_equal 1, sent_count

          healthy_stream.rewind
          output = healthy_stream.read
          assert_includes output, '"method":"test"'

          # Session 1 should have been cleaned up.
          assert_not @transport.instance_variable_get(:@sessions).key?(session_id1)

          # Session 2 should still exist.
          assert @transport.instance_variable_get(:@sessions).key?(session_id2)
        end

        test "send_notification to a session writes outside the mutex" do
          session_id = initialize_test_session
          writes = install_mutex_probe_stream(session_id)

          result = @transport.send_notification("test", { message: "hi" }, session_id: session_id)

          assert result
          assert_equal 1, writes[:total]
          assert_equal 0, writes[:under_mutex], "notification write must not hold @mutex"
        end

        test "send_notification broadcast writes outside the mutex" do
          session_id1 = initialize_test_session(id: "1")
          session_id2 = initialize_test_session(id: "2")
          writes1 = install_mutex_probe_stream(session_id1)
          writes2 = install_mutex_probe_stream(session_id2)

          sent_count = @transport.send_notification("broadcast", { message: "hi" }, **{})

          assert_equal 2, sent_count
          assert_equal 0, writes1[:under_mutex], "broadcast write must not hold @mutex"
          assert_equal 0, writes2[:under_mutex], "broadcast write must not hold @mutex"
        end

        test "send_keepalive_ping writes outside the mutex" do
          session_id = initialize_test_session
          writes = install_mutex_probe_stream(session_id)
          stream = @transport.instance_variable_get(:@sessions).fetch(session_id).fetch(:get_sse_stream)

          @transport.send(:send_keepalive_ping, session_id, stream)

          assert_equal 1, writes[:total]
          assert_equal 0, writes[:under_mutex], "keepalive write must not hold @mutex"
        end

        test "send_request writes outside the mutex" do
          session_id = initialize_test_session
          writes = install_mutex_probe_stream(session_id)

          result_queue = Queue.new
          thread = Thread.new do
            result_queue.push(@transport.send_request("ping", nil, session_id: session_id))
          end

          # Wait until the request has been written to the probe stream.
          Thread.pass until writes[:total].positive?

          request_id = @transport.instance_variable_get(:@pending_responses).keys.first
          @transport.send(:handle_response, { jsonrpc: "2.0", id: request_id, result: {} }, session_id: session_id)

          result_queue.pop
          thread.join

          assert_equal 1, writes[:total]
          assert_equal 0, writes[:under_mutex], "server-to-client request write must not hold @mutex"
        end

        test "send_keepalive_ping handles Errno::ECONNRESET gracefully" do
          # Create and initialize a session.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Use a mock stream that raises Errno::ECONNRESET on write.
          mock_stream = Object.new
          mock_stream.define_singleton_method(:write) { |_data| raise Errno::ECONNRESET }
          mock_stream.define_singleton_method(:close) {}

          # Connect with SSE using the mock stream.
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(mock_stream) if response[2].is_a?(Proc)

          # Give the stream time to set up.
          sleep(0.1)

          # send_keepalive_ping is private; re-raises to exit the keepalive loop.
          # Errno::ECONNRESET should be caught by the rescue clause (which reports
          # the exception) before being re-raised. Verify that exception_reporter
          # is called — this fails if ECONNRESET is not in the rescue list.
          reported_errors = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, context) { reported_errors << [error, context] }

          begin
            assert_raises(Errno::ECONNRESET) do
              @transport.send(:send_keepalive_ping, session_id, mock_stream)
            end

            assert_equal(1, reported_errors.size)
            assert_instance_of(Errno::ECONNRESET, reported_errors.first[0])
            assert_equal("Stream closed", reported_errors.first[1][:error])
          ensure
            MCP.configuration.exception_reporter = original_reporter
          end
        end

        test "GET stream keepalive detects a dead peer on a session opened without a token" do
          session_id = initialize_test_session
          dead_peer = Object.new
          dead_peer.define_singleton_method(:write) { |_data| raise Errno::ECONNRESET }
          dead_peer.define_singleton_method(:close) {}
          # The keepalive tick is a fixed 30 seconds; skipping the wait lets the first ping run at once.
          @transport.stubs(:wait_for_get_keepalive_tick)

          response = @transport.handle_request(create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id }))
          response[2].call(dead_peer)

          # Only the keepalive thread notices the dead peer; without it the session lingers until the idle timeout.
          wait_until { !@transport.instance_variable_get(:@sessions).key?(session_id) }

          refute(@transport.instance_variable_get(:@sessions).key?(session_id))
        end

        test "the keepalive thread of a GET stream ends with the session, whichever way it ends" do
          delete = ->(session_id) { @transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id })) }
          close = ->(_session_id) { @transport.close }

          threads = record_keepalive_threads(@transport)

          [delete, close].each_with_index do |ending, index|
            session_id = initialize_test_session
            open_get_stream(session_id)
            assert_equal index + 1, threads.size
            wait_until_between_keepalives(threads[index])

            ending.call(session_id)

            assert threads[index].join(2), "the keepalive thread outlived its session"
          end
        end

        test "the keepalive thread of a GET stream ends when the stream is detached and the session stays" do
          session_id = initialize_test_session
          threads = record_keepalive_threads(@transport)
          open_get_stream(session_id)
          stream = @transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream]
          wait_until_between_keepalives(threads[0])

          @transport.send(:close_get_stream, session_id, stream)

          assert threads[0].join(2), "the keepalive thread outlived its stream"

          open_get_stream(session_id)
          wait_until_between_keepalives(threads[1])
        end

        test "responds with 405 for unsupported methods" do
          request = create_rack_request(
            "PUT",
            "/",
            {},
          )

          response = @transport.handle_request(request)
          assert_equal 405, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_equal "Method not allowed", body["error"]["message"]
        end

        test "POST request without Content-Type returns 415" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            { "HTTP_ACCEPT" => "application/json, text/event-stream" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 415, response[0]

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_equal "Unsupported Media Type: Content-Type must be application/json", body["error"]["message"]
        end

        test "POST request with wrong Content-Type returns 415" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "text/plain",
              "HTTP_ACCEPT" => "application/json, text/event-stream",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 415, response[0]
        end

        test "POST request with Content-Type including charset succeeds" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json; charset=utf-8",
              "HTTP_ACCEPT" => "application/json, text/event-stream",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "POST request without Accept header returns 406" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 406, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "Not Acceptable: Accept header must include application/json and text/event-stream",
            body["error"]["message"]
        end

        test "POST request with Accept header missing text/event-stream returns 406" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "application/json",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 406, response[0]

          body = JSON.parse(response[2][0])
          assert_equal "Not Acceptable: Accept header must include application/json and text/event-stream",
            body["error"]["message"]
        end

        test "POST request with Accept header missing application/json returns 406" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "text/event-stream",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 406, response[0]

          body = JSON.parse(response[2][0])
          assert_equal "Not Acceptable: Accept header must include application/json and text/event-stream",
            body["error"]["message"]
        end

        test "POST request with valid Accept header succeeds" do
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "application/json, text/event-stream",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "POST request with Accept header containing quality values succeeds" do
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "application/json;q=0.9, text/event-stream;q=0.8",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "POST request refuses Accept members with zero quality" do
          [
            "application/json, text/event-stream;q=0",
            "application/json, text/event-stream;q=0.0",
            "application/json, text/event-stream;q=0.000",
            "application/json, text/event-stream;Q=0",
            "application/json, text/event-stream ; q = 0",
            "application/json;q=0.5, text/event-stream;q=0",
          ].each do |accept|
            request = create_rack_request_without_accept(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_ACCEPT" => accept,
              },
              { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
            )

            response = @transport.handle_request(request)
            assert_equal 406, response[0], accept.inspect
          end
        end

        test "POST request accepts a parameterised Accept member with zero quality" do
          [
            "text/event-stream;level=1;q=0, application/json, text/event-stream",
            "text/event-stream, application/json, text/event-stream;level=1;q=0",
          ].each do |accept|
            request = create_rack_request_without_accept(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_ACCEPT" => accept,
              },
              { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
            )

            response = @transport.handle_request(request)
            assert_equal 200, response[0], accept.inspect
          end
        end

        test "POST request prefers the higher quality among equally specific Accept members" do
          [
            "text/event-stream;q=0, application/json, text/event-stream",
            "text/event-stream, application/json, text/event-stream;q=0",
          ].each do |accept|
            request = create_rack_request_without_accept(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_ACCEPT" => accept,
              },
              { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
            )

            response = @transport.handle_request(request)
            assert_equal 200, response[0], accept.inspect
          end
        end

        test "POST request refuses wildcard Accept ranges with zero quality" do
          ["*/*;q=0", "*/*, text/event-stream;q=0", "application/*, text/event-stream;q=0"].each do |accept|
            request = create_rack_request_without_accept(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_ACCEPT" => accept,
              },
              { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
            )

            response = @transport.handle_request(request)
            assert_equal 406, response[0], accept.inspect
          end
        end

        test "POST request lets an exact Accept type override a wildcard" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "*/*;q=0, application/json;q=1, text/event-stream;q=1",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "POST request accepts malformed q values as before" do
          [
            "application/json, text/event-stream;q=banana",
            "application/json, text/event-stream;q=",
            "application/json, text/event-stream;q=1.5",
          ].each do |accept|
            request = create_rack_request_without_accept(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_ACCEPT" => accept,
              },
              { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
            )

            response = @transport.handle_request(request)
            assert_equal 200, response[0], accept.inspect
          end
        end

        test "POST request with empty members in the Accept header succeeds" do
          ["application/json,,text/event-stream", ", application/json, text/event-stream"].each do |accept|
            request = create_rack_request_without_accept(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_ACCEPT" => accept,
              },
              { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
            )

            response = @transport.handle_request(request)
            assert_equal 200, response[0], accept.inspect
          end
        end

        test "POST request with Accept: */* succeeds" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "*/*",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "POST request with mixed-case Accept header succeeds" do
          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "Application/JSON, Text/Event-Stream",
            },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "GET request with upper-case Accept header succeeds" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request_without_accept(
            "GET",
            "/",
            {
              "HTTP_ACCEPT" => "TEXT/EVENT-STREAM",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
        end

        test "GET request without Accept header returns 406" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request_without_accept(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )

          response = @transport.handle_request(request)
          assert_equal 406, response[0]

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
          assert_equal "Not Acceptable: Accept header must include text/event-stream", body["error"]["message"]
        end

        test "GET request with Accept header missing text/event-stream returns 406" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request_without_accept(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_ACCEPT" => "application/json",
            },
          )

          response = @transport.handle_request(request)
          assert_equal 406, response[0]

          body = JSON.parse(response[2][0])
          assert_equal "Not Acceptable: Accept header must include text/event-stream", body["error"]["message"]
        end

        test "GET request with valid Accept header succeeds" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_ACCEPT" => "text/event-stream",
            },
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
        end

        test "GET request with an empty member in the Accept header succeeds" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_ACCEPT" => ",text/event-stream",
            },
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
        end

        test "GET request with Accept: */* succeeds" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request_without_accept(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_ACCEPT" => "*/*",
            },
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
        end

        test "GET request refuses Accept header with zero quality" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          [
            "text/event-stream;q=0",
            "text/event-stream;q=0.0",
            "text/event-stream;Q=0",
            "*/*;q=0",
            "*/*, text/event-stream;q=0",
          ].each do |accept|
            request = create_rack_request_without_accept(
              "GET",
              "/",
              {
                "HTTP_MCP_SESSION_ID" => session_id,
                "HTTP_ACCEPT" => accept,
              },
            )

            response = @transport.handle_request(request)
            assert_equal 406, response[0], accept.inspect
          end
        end

        test "GET request lets an exact Accept type override a wildcard" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request_without_accept(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_ACCEPT" => "*/*;q=0, text/event-stream;q=1",
            },
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
        end

        test "POST initialize request ignores MCP-Protocol-Version header among legacy versions" do
          # Per SEP-2575 header-primary routing, stable-only header values stay on the legacy path
          # where `initialize` treats the body `params.protocolVersion` as authoritative.
          # An unknown header value routes to the modern path (see the test below), and so does 2026-07-28.
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_PROTOCOL_VERSION" => "2024-11-05",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "POST initialize request with a non-legacy MCP-Protocol-Version header is rejected as modern traffic" do
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_PROTOCOL_VERSION" => "1900-01-01",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32022, body.dig("error", "code"))
          assert_equal "1900-01-01", body.dig("error", "data", "requested")
        end

        test "POST initialize request negotiates body protocolVersion when header is an older supported version" do
          older_version = "2025-06-18"
          assert_includes Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS, older_version
          refute_equal Configuration::LATEST_STABLE_PROTOCOL_VERSION, older_version

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_PROTOCOL_VERSION" => older_version,
            },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "init",
              params: initialize_params,
            }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          body = JSON.parse(response[2][0])
          # The body's requested version drives negotiation (not the older header);
          # the default modern request is counter-offered the latest handshake version.
          assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, body["result"]["protocolVersion"]
        end

        test "POST initialize request negotiates body protocolVersion when header is a newer supported version" do
          older_version = "2025-06-18"
          assert_includes Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS, older_version
          refute_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, older_version

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_PROTOCOL_VERSION" => Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION,
            },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "init",
              params: initialize_params(protocolVersion: older_version),
            }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          body = JSON.parse(response[2][0])
          assert_equal older_version, body["result"]["protocolVersion"]
        end

        test "POST request with unsupported MCP-Protocol-Version returns 400" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => "1999-01-01",
            },
            { jsonrpc: "2.0", method: "tools/list", id: "list" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          # Per SEP-2575 header-primary routing, a non-legacy version is modern traffic and
          # receives `-32022` with the supported list instead of the legacy `-32600` message.
          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          assert_equal(-32022, body["error"]["code"])
          assert_equal "1999-01-01", body.dig("error", "data", "requested")
          assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, body.dig("error", "data", "supported")
        end

        test "POST request with malformed MCP-Protocol-Version returns 400" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => "not-a-version",
            },
            { jsonrpc: "2.0", method: "tools/list", id: "list" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]

          body = JSON.parse(response[2][0])
          assert_equal(-32022, body["error"]["code"])
          assert_equal "not-a-version", body.dig("error", "data", "requested")
        end

        test "POST request with supported MCP-Protocol-Version succeeds" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION,
            },
            { jsonrpc: "2.0", method: "tools/list", id: "list" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "POST request without MCP-Protocol-Version header succeeds" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "tools/list", id: "list" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "missing MCP-Protocol-Version header falls back to default for validation" do
          # The constant is frozen, so swap it out instead of stubbing `include?` on it.
          original_versions = MCP::Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS
          MCP::Configuration.send(:remove_const, :SUPPORTED_STABLE_PROTOCOL_VERSIONS)
          MCP::Configuration.const_set(:SUPPORTED_STABLE_PROTOCOL_VERSIONS, [].freeze)

          request = Rack::Request.new(
            "REQUEST_METHOD" => "POST",
            "PATH_INFO" => "/",
            "rack.input" => StringIO.new(""),
          )

          response = @transport.send(:validate_protocol_version_header, request)
          assert_equal(400, response[0])

          body = JSON.parse(response[2][0])
          assert_includes(body["error"]["message"], MCP::Configuration::DEFAULT_NEGOTIATED_PROTOCOL_VERSION)
        ensure
          MCP::Configuration.send(:remove_const, :SUPPORTED_STABLE_PROTOCOL_VERSIONS)
          MCP::Configuration.const_set(:SUPPORTED_STABLE_PROTOCOL_VERSIONS, original_versions)
        end

        test "POST request with empty MCP-Protocol-Version header returns 400" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => "",
            },
            { jsonrpc: "2.0", method: "tools/list", id: "list" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]

          body = JSON.parse(response[2][0])
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
        end

        test "POST request with array body and unsupported MCP-Protocol-Version returns 400" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => "1999-01-01",
            },
            [{ jsonrpc: "2.0", method: "tools/list", id: "list" }].to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]

          body = JSON.parse(response[2][0])
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, body["error"]["code"]
        end

        test "GET request with a non-legacy MCP-Protocol-Version returns 405" do
          # Per SEP-2575 header-primary routing, a non-legacy version is modern traffic,
          # and the modern lifecycle removed the GET listening stream.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => "1999-01-01",
            },
          )

          response = @transport.handle_request(request)
          assert_equal 405, response[0]
        end

        test "GET request without MCP-Protocol-Version header succeeds" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
        end

        test "DELETE request with a non-legacy MCP-Protocol-Version returns 405" do
          # Per SEP-2575 header-primary routing, a non-legacy version is modern traffic,
          # and the modern lifecycle has no DELETE (there is no session to terminate).
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "DELETE",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => "1999-01-01",
            },
          )

          response = @transport.handle_request(request)
          assert_equal 405, response[0]
        end

        test "DELETE request with a non-legacy MCP-Protocol-Version returns 405 in stateless mode" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_PROTOCOL_VERSION" => "1999-01-01" },
          )

          response = stateless_transport.handle_request(request)
          assert_equal 405, response[0]
        end

        test "DELETE request with an unknown session and a non-legacy MCP-Protocol-Version returns 405" do
          # Header-primary routing (SEP-2575) decides the era before any session validation.
          request = create_rack_request(
            "DELETE",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => "unknown-session-id",
              "HTTP_MCP_PROTOCOL_VERSION" => "1999-01-01",
            },
          )

          response = @transport.handle_request(request)
          assert_equal 405, response[0]
        end

        test "stateless mode allows requests without session IDs, responding with no session ID" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = stateless_transport.handle_request(init_request)
          assert_nil init_response[1]["mcp-session-id"]
        end

        test "stateless mode responds without any session ID when session ID is present" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => "unseen_session_id",
            },
            { jsonrpc: "2.0", method: "ping", id: "123" }.to_json,
          )

          response = stateless_transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal(
            {
              "content-type" => "application/json",
            },
            response[1],
          )

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          assert_equal "123", body["id"]
        end

        test "stateless mode responds with 405 when SSE is requested" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          get_request = create_rack_request(
            "GET",
            "/",
            {
              "CONTENT_TYPE" => "application/json,text/event-stream",
            },
          )
          response = stateless_transport.handle_request(get_request)
          assert_equal 405, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "Method not allowed", body["error"]["message"]
        end

        test "stateless mode silently responds with success to session DELETE when session ID is not present" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          delete_request = create_rack_request(
            "DELETE",
            "/",
            {},
          )
          response = stateless_transport.handle_request(delete_request)
          assert_equal 200, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert body["success"]
        end

        test "stateless mode silently responds with success to session DELETE when session ID is provided" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          delete_request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => "session_id" },
          )
          response = stateless_transport.handle_request(delete_request)
          assert_equal 200, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert body["success"]
        end

        test "stateless mode does not support server-sent events" do
          # Notifications have no stream to ride in stateless mode; the transport reports non-delivery
          # instead of raising so per-request session notify_* helpers degrade gracefully (SEP-2567).
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          result = stateless_transport.send_notification(
            "test_notification",
            { message: "Hello" },
            session_id: "some_session_id",
          )

          refute result
        end

        test "stateless mode does not leak client info onto the shared server" do
          # Each stateless POST runs against an ephemeral per-request session (SEP-2567); concurrent requests
          # must never observe another client's identity through the shared Server instance.
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: 1,
              params: {
                protocolVersion: "2025-11-25",
                capabilities: { roots: {} },
                clientInfo: { name: "client-a", version: "1.0" },
              },
            }.to_json,
          )
          response = stateless_transport.handle_request(request)

          assert_equal 200, response[0]
          assert_nil @server.client_capabilities
          assert_nil @server.instance_variable_get(:@client)
        end

        test "stateless mode allows repeated initialize requests" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          2.times do |i|
            request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json" },
              {
                jsonrpc: "2.0",
                method: "initialize",
                id: i + 1,
                params: initialize_params(clientInfo: { name: "client-#{i}", version: "1.0" }),
              }.to_json,
            )
            response = stateless_transport.handle_request(request)

            assert_equal 200, response[0]
            body = JSON.parse(response[2][0])
            assert body.key?("result"), "initialize ##{i + 1} should succeed, got #{body.inspect}"
            refute response[1].key?("mcp-session-id")
          end
        end

        test "stateless mode skips progress notifications without raising" do
          reported = []
          configuration = MCP::Configuration.new
          configuration.exception_reporter = ->(exception, _context) { reported << exception }

          server = Server.new(name: "stateless_progress_test", configuration: configuration)
          server.define_tool(name: "progress_tool") do |server_context:|
            server_context.report_progress(50, total: 100)
            Tool::Response.new([{ type: "text", text: "ok" }])
          end
          stateless_transport = StreamableHTTPTransport.new(server, stateless: true)

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "tools/call",
              id: 1,
              params: { name: "progress_tool", arguments: {}, _meta: { progressToken: "tok" } },
            }.to_json,
          )
          response = stateless_transport.handle_request(request)

          assert_equal 200, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "ok", body.dig("result", "content", 0, "text")
          assert_empty reported
        end

        test "stateless mode responds with 202 when client sends a notification/initialized request" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "notifications/initialized" }.to_json,
          )

          response = stateless_transport.handle_request(request)
          assert_equal 202, response[0]
          assert_equal({}, response[1])

          body = response[2][0]
          assert_nil(body)
        end

        test "POST request returns SSE response even with GET SSE connected" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect with GET SSE
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)
          sleep(0.1)

          # POST request should return SSE, not 202
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]

          post_io = StringIO.new
          response[2].call(post_io)
          body = JSON.parse(post_io.string.match(/^data: (.+)$/)[1])
          assert_equal "456", body["id"]
        end

        test "a reply that cannot be generated is answered with Internal error on the legacy SSE path" do
          reported = []
          configuration = MCP::Configuration.new
          configuration.exception_reporter = ->(e, context) { reported << [e.class, context] }
          @server = Server.new(name: "test_server", configuration: configuration)
          @server.define_tool(name: "invalid_text") do
            Tool::Response.new([{ type: "text", text: "\xFF".dup.force_encoding(Encoding::UTF_8) }])
          end
          @transport.close
          @transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil)
          session_id = initialize_test_session

          response = @transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "invalid_text", arguments: {} } }.to_json,
          ))
          io = StringIO.new
          response[2].call(io)

          assert_equal 200, response[0]
          assert_equal(
            { "jsonrpc" => "2.0", "id" => 2, "error" => { "code" => -32603, "message" => "Internal error" } },
            JSON.parse(io.string[/^data: (.+)$/, 1]),
          )
          assert_equal([[JSON::GeneratorError, { error: "Failed to generate response" }]], reported)
        end

        test "a reply that cannot be generated is answered with Internal error in JSON response mode" do
          reported = []
          configuration = MCP::Configuration.new
          configuration.exception_reporter = ->(e, context) { reported << [e.class, context] }
          server = Server.new(name: "test", configuration: configuration)
          server.define_tool(name: "invalid_text") do
            Tool::Response.new([{ type: "text", text: "\xFF".dup.force_encoding(Encoding::UTF_8) }])
          end
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          session_id = transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          ))[1]["mcp-session-id"]

          response = transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "invalid_text", arguments: {} } }.to_json,
          ))

          assert_equal 200, response[0]
          assert_equal(
            { "jsonrpc" => "2.0", "id" => 2, "error" => { "code" => -32603, "message" => "Internal error" } },
            JSON.parse(response[2][0]),
          )
          assert_equal([[JSON::GeneratorError, { error: "Failed to generate response" }]], reported)
        ensure
          transport.close
        end

        test "JSON response mode returns application/json for POST requests" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          )

          response = transport.handle_request(request)
          assert_equal(200, response[0])
          assert_equal("application/json", response[1]["content-type"])

          body = JSON.parse(response[2][0])
          assert_equal("1", body["id"])
        ensure
          transport.close
        end

        test "JSON response mode accepts application/json only in Accept header" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "application/json",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          response = transport.handle_request(request)
          assert_equal(200, response[0])
        ensure
          transport.close
        end

        test "JSON response mode returns 406 when Accept header is missing" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          request = create_rack_request_without_accept(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          response = transport.handle_request(request)
          assert_equal(406, response[0])
        ensure
          transport.close
        end

        test "JSON response mode accepts wildcard Accept header" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          request = create_rack_request_without_accept(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ACCEPT" => "*/*",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          response = transport.handle_request(request)
          assert_equal(200, response[0])
        ensure
          transport.close
        end

        test "JSON response mode drops notifications during tool execution" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          server.logging_message_notification = MCP::LoggingMessageNotification.new(level: "debug")
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          server.define_tool(name: "log_tool") do |server_context:|
            server_context.notify_log_message(data: "should be dropped", level: "info")
            Tool::Response.new([{ type: "text", text: "ok" }])
          end
          server.server_context = server

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "init",
              params: initialize_params,
            }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          tool_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: "call-1",
              method: "tools/call",
              params: { name: "log_tool", arguments: {} },
            }.to_json,
          )

          response = transport.handle_request(tool_request)
          assert_equal(200, response[0])
          assert_equal("application/json", response[1]["content-type"])

          body = JSON.parse(response[2][0])
          assert_equal("call-1", body["id"])
          refute_includes(response[2][0], "should be dropped")
        ensure
          transport.close
        end

        test "JSON response mode drops notifications even with GET SSE connected" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          server.logging_message_notification = MCP::LoggingMessageNotification.new(level: "debug")
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          server.define_tool(name: "log_tool") do |server_context:|
            server_context.notify_log_message(data: "should not leak", level: "info")
            Tool::Response.new([{ type: "text", text: "ok" }])
          end
          server.server_context = server

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "init",
              params: initialize_params,
            }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect GET SSE.
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          get_response = transport.handle_request(get_request)
          get_response[2].call(io) if get_response[2].is_a?(Proc)
          sleep(0.1)

          # Call tool that sends a notification.
          tool_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: "call-1",
              method: "tools/call",
              params: { name: "log_tool", arguments: {} },
            }.to_json,
          )

          response = transport.handle_request(tool_request)
          assert_equal(200, response[0])
          assert_equal("application/json", response[1]["content-type"])

          # Notification should NOT leak to GET SSE stream.
          io.rewind
          refute_includes(io.read, "should not leak")
        ensure
          transport.close
        end

        test "JSON response mode raises on send_request (sampling)" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          error = assert_raises(RuntimeError) do
            transport.send_request("sampling/createMessage", { messages: [] }, session_id: "s1")
          end

          assert_equal("JSON response mode does not support server-to-client requests.", error.message)
        ensure
          transport.close
        end

        test "JSON response mode raises on send_request (roots/list)" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          error = assert_raises(RuntimeError) do
            transport.send_request("roots/list", nil, session_id: "s1")
          end

          assert_equal("JSON response mode does not support server-to-client requests.", error.message)
        ensure
          transport.close
        end

        test "JSON response mode raises on send_request (elicitation/create)" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          error = assert_raises(RuntimeError) do
            transport.send_request(
              "elicitation/create",
              { mode: "form", message: "test", requestedSchema: {} },
              session_id: "s1",
            )
          end

          assert_equal("JSON response mode does not support server-to-client requests.", error.message)
        ensure
          transport.close
        end

        test "JSON response mode allows broadcast notifications via GET SSE" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          server.server_context = server

          server.define_tool(name: "notify_tool") do |server_context:|
            server_context.notify_tools_list_changed
            Tool::Response.new([{ type: "text", text: "ok" }])
          end

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "init",
              params: initialize_params,
            }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect GET SSE.
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          get_response = transport.handle_request(get_request)
          get_response[2].call(io) if get_response[2].is_a?(Proc)
          sleep(0.1)

          # Call tool that triggers a broadcast notification.
          tool_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: "call-1",
              method: "tools/call",
              params: { name: "notify_tool", arguments: {} },
            }.to_json,
          )

          response = transport.handle_request(tool_request)
          assert_equal(200, response[0])
          assert_equal("application/json", response[1]["content-type"])

          # Broadcast notification should arrive on GET SSE stream.
          io.rewind
          assert_includes(io.read, "notifications/tools/list_changed")
        ensure
          transport.close
        end

        test "JSON response mode with stateless returns application/json without session ID" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, stateless: true, enable_json_response: true)
          server.transport = transport

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          )

          response = transport.handle_request(request)
          assert_equal(200, response[0])
          assert_equal("application/json", response[1]["content-type"])
          assert_nil(response[1]["mcp-session-id"])

          body = JSON.parse(response[2][0])
          assert_equal("1", body["id"])
        ensure
          transport.close
        end

        test "JSON response mode with stateless returns 405 on GET" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, stateless: true, enable_json_response: true)
          server.transport = transport

          request = create_rack_request("GET", "/", {})

          response = transport.handle_request(request)
          assert_equal(405, response[0])
        ensure
          transport.close
        end

        test "JSON response mode delivers session-scoped standalone notifications via GET SSE" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          server.server_context = server

          server.define_tool(name: "touch_tool") do |server_context:|
            server_context.notify_resources_updated(uri: "file:///example.txt")
            Tool::Response.new([{ type: "text", text: "ok" }])
          end

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "init",
              params: initialize_params,
            }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          get_response = transport.handle_request(get_request)
          get_response[2].call(io) if get_response[2].is_a?(Proc)
          sleep(0.1)

          tool_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: "call-1",
              method: "tools/call",
              params: { name: "touch_tool", arguments: {} },
            }.to_json,
          )

          response = transport.handle_request(tool_request)
          assert_equal(200, response[0])
          assert_equal("application/json", response[1]["content-type"])

          io.rewind
          assert_includes(io.read, "notifications/resources/updated")
        ensure
          transport.close
        end

        test "handle post request with a standard error" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "4567", params: initialize_params }.to_json,
          )

          @transport.define_singleton_method(:extract_session_id) do |_request|
            raise StandardError, "Test error"
          end

          response = @transport.handle_request(request)
          assert_equal 500, response[0]
          assert_equal({ "content-type" => "application/json" }, response[1])

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          refute body.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INTERNAL_ERROR, body["error"]["code"]
          assert_equal "Internal server error", body["error"]["message"]
        end

        test "send_request raises error in stateless mode" do
          stateless_transport = StreamableHTTPTransport.new(@server, stateless: true)

          error = assert_raises(RuntimeError) do
            stateless_transport.send_request("sampling/createMessage", { "messages" => [] })
          end

          assert_equal("Stateless mode does not support server-to-client requests.", error.message)
        end

        test "send_request refuses to run at all in the modern lifecycle" do
          # SEP-2575 removes server-initiated requests, so a modern handler reaching for elicitation or sampling
          # is told why rather than being sent down a path that fails on an unrelated session lookup.
          modern_session = ServerSession.new(server: @server, transport: @transport, session_id: "modern-1", era: :modern)

          error = assert_raises(RuntimeError) do
            @transport.send_request("elicitation/create", { message: "hi" }, session_id: "modern-1", server_session: modern_session)
          end

          assert_equal("Server-initiated requests are not available in the modern lifecycle (SEP-2575).", error.message)
        end

        test "send_request raises error when session_id is not provided" do
          error = assert_raises(RuntimeError) do
            @transport.send_request("sampling/createMessage", { "messages" => [] })
          end

          assert_equal("session_id is required for server-to-client requests.", error.message)
        end

        test "send_request raises error when session is not found" do
          error = assert_raises(RuntimeError) do
            @transport.send_request("sampling/createMessage", { "messages" => [] }, session_id: "nonexistent")
          end

          assert_equal("Session not found: nonexistent.", error.message)
        end

        test "send_request raises error when no active SSE streams" do
          # Create session but do NOT connect SSE.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          error = assert_raises(RuntimeError) do
            @transport.send_request("sampling/createMessage", { "messages" => [] }, session_id: session_id)
          end

          assert_equal("No active stream for sampling/createMessage request.", error.message)
        end

        test "send_request sends via SSE and waits for response" do
          # Create session.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect SSE.
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1) # Give the stream time to set up.

          # Send request in background.
          result_queue = Queue.new
          Thread.new do
            result = @transport.send_request(
              "sampling/createMessage",
              { messages: [{ role: "user", content: { type: "text", text: "Hello" } }], maxTokens: 100 },
              session_id: session_id,
            )
            result_queue.push(result)
          end

          sleep(0.1) # Wait for the request to be sent.

          # Verify request was sent to stream.
          io.rewind
          output = io.read
          assert_includes output, "sampling/createMessage"

          # Parse the sent request to get its ID.
          data_lines = output.lines.select { |line| line.start_with?("data: ") }
          request_data = JSON.parse(data_lines.first.sub("data: ", ""))
          request_id = request_data["id"]

          # Simulate client response.
          client_response = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: request_id,
              result: { role: "assistant", content: { type: "text", text: "Hi there" } },
            }.to_json,
          )
          @transport.handle_request(client_response)

          # Get result.
          result = result_queue.pop
          assert_equal "assistant", result[:role]
          assert_equal "Hi there", result[:content][:text]
        end

        test "send_request times out when the client never answers" do
          # The spec asks implementations to bound every sent request so an unanswered one cannot
          # exhaust the sender's resources.
          transport = StreamableHTTPTransport.new(@server, server_to_client_request_timeout: 0.05)
          session_id = open_sse_session(transport)

          error = assert_raises(MCP::Server::RequestTimeoutError) do
            transport.send_request("sampling/createMessage", { messages: [] }, session_id: session_id)
          end

          assert_equal 0.05, error.timeout
          assert_includes error.message, "sampling/createMessage"

          # Left uncaught in a handler, the originating request is answered with a timeout code rather than
          # a generic internal error, so the peer that failed to answer can tell the two apart.
          assert_equal(-32001, error.error_code)
        ensure
          transport.close
        end

        test "send_request timeout is overridable per request" do
          transport = StreamableHTTPTransport.new(@server, server_to_client_request_timeout: 60)
          session_id = open_sse_session(transport)

          error = assert_raises(MCP::Server::RequestTimeoutError) do
            transport.send_request("ping", nil, session_id: session_id, timeout: 0.05)
          end

          assert_equal 0.05, error.timeout
        ensure
          transport.close
        end

        test "send_request tells the peer it gave up when the timeout fires" do
          # These requests only happen on 2025-11-25 and earlier connections, whose spec asks the sender
          # to issue a cancellation notification for the request it stops waiting on.
          transport = StreamableHTTPTransport.new(@server, server_to_client_request_timeout: 0.05)
          io = StringIO.new
          session_id = open_sse_session(transport, io: io)
          session = transport.instance_variable_get(:@sessions)[session_id][:server_session]

          assert_raises(MCP::Server::RequestTimeoutError) do
            transport.send_request("ping", nil, session_id: session_id, server_session: session)
          end

          events = io.string.lines.grep(/\Adata: /).map { |line| JSON.parse(line.sub("data: ", "")) }
          cancellation = events.find { |event| event["method"] == "notifications/cancelled" }
          refute_nil cancellation, "expected the peer to be told the request was abandoned"
          assert_match(/Timed out after 0.05 seconds/, cancellation.dig("params", "reason"))
        ensure
          transport.close
        end

        test "send_request returns the response when it arrives before the timeout" do
          transport = StreamableHTTPTransport.new(@server, server_to_client_request_timeout: 30)
          io = StringIO.new
          session_id = open_sse_session(transport, io: io)

          result_queue = Queue.new
          Thread.new do
            result_queue.push(transport.send_request("ping", nil, session_id: session_id))
          end
          wait_until { io.string.include?("ping") }

          request_id = JSON.parse(io.string.lines.grep(/\Adata: /).first.sub("data: ", ""))["id"]
          transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: request_id, result: { ok: true } }.to_json,
          ))

          assert_equal({ ok: true }, result_queue.pop)
        ensure
          transport.close
        end

        test "server_to_client_request_timeout rejects a non-positive value" do
          assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, server_to_client_request_timeout: 0) }
          assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, server_to_client_request_timeout: -1) }
          assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, server_to_client_request_timeout: nil) }
        end

        test "send_request with related_request_id rides the originating POST stream, not the GET stream" do
          # Per SEP-2260, server-to-client requests associated with a client request are delivered on
          # that request's POST SSE response stream rather than the standalone GET stream.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect GET SSE.
          get_io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(get_io) if response[2].is_a?(Proc)
          sleep(0.1)

          # Register an in-flight POST request stream for "req-1".
          post_io = StringIO.new
          @transport.instance_variable_get(:@sessions)[session_id][:post_request_streams] = { "req-1" => post_io }

          result_queue = Queue.new
          Thread.new do
            result = @transport.send_request(
              "roots/list",
              nil,
              session_id: session_id,
              related_request_id: "req-1",
            )
            result_queue.push(result)
          end

          sleep(0.1)

          post_io.rewind
          post_output = post_io.read
          assert_includes post_output, "roots/list"

          get_io.rewind
          refute_includes get_io.read, "roots/list"

          # Respond so the background send_request completes.
          data_lines = post_output.lines.select { |line| line.start_with?("data: ") }
          request_id = JSON.parse(data_lines.first.sub("data: ", ""))["id"]
          client_response = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: request_id, result: { roots: [] } }.to_json,
          )
          @transport.handle_request(client_response)

          assert_equal({ roots: [] }, result_queue.pop)
        end

        test "send_request ignores response from wrong session" do
          # Create two sessions.
          init_a = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init-a", params: initialize_params }.to_json,
          )
          resp_a = @transport.handle_request(init_a)
          session_a = resp_a[1]["mcp-session-id"]

          init_b = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init-b", params: initialize_params }.to_json,
          )
          resp_b = @transport.handle_request(init_b)
          session_b = resp_b[1]["mcp-session-id"]

          # Connect SSE for session A.
          io_a = StringIO.new
          get_a = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_a })
          response_a = @transport.handle_request(get_a)
          response_a[2].call(io_a) if response_a[2].is_a?(Proc)

          sleep(0.1) # Give the stream time to set up.

          # Send sampling request targeting session A.
          result_queue = Queue.new
          Thread.new do
            result = @transport.send_request(
              "sampling/createMessage",
              { messages: [{ role: "user", content: { type: "text", text: "Hello" } }], maxTokens: 100 },
              session_id: session_a,
            )
            result_queue.push(result)
          end

          sleep(0.1) # Wait for the request to be sent.

          # Get the request ID from session A's stream.
          io_a.rewind
          data_lines = io_a.read.lines.select { |line| line.start_with?("data: ") }
          request_data = JSON.parse(data_lines.first.sub("data: ", ""))
          request_id = request_data["id"]

          # Session B tries to respond (cross-session injection attempt).
          cross_session_response = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_b },
            { jsonrpc: "2.0", id: request_id, result: { role: "assistant", content: { type: "text", text: "injected" } } }.to_json,
          )
          @transport.handle_request(cross_session_response)

          # The request should still be pending (not resolved by wrong session).
          assert_empty(result_queue, "Response from wrong session should be ignored")

          # Now send the correct response from session A.
          correct_response = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_a },
            { jsonrpc: "2.0", id: request_id, result: { role: "assistant", content: { type: "text", text: "correct" } } }.to_json,
          )
          @transport.handle_request(correct_response)

          result = result_queue.pop
          assert_equal "correct", result[:content][:text]
        end

        test "send_request with parent_cancellation unblocks with MCP::CancelledError when cancelled" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          io = StringIO.new
          get_request = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id })
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1)

          cancellation = MCP::Cancellation.new(request_id: "parent-1")
          server_session = @transport.instance_variable_get(:@sessions)[session_id][:server_session]

          result_queue = Queue.new
          Thread.new do
            @transport.send_request(
              "sampling/createMessage",
              { messages: [] },
              session_id: session_id,
              parent_cancellation: cancellation,
              server_session: server_session,
            )
          rescue => e
            result_queue.push(e)
          end

          sleep(0.1)
          cancellation.cancel(reason: "parent cancelled")

          error = result_queue.pop
          assert_kind_of MCP::CancelledError, error
        end

        test "send_request with parent_cancellation unblocks when the cancellation cannot be sent to the client" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          io = StringIO.new
          get_request = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id })
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1)

          cancellation = MCP::Cancellation.new(request_id: "parent-1")
          server_session = @transport.instance_variable_get(:@sessions)[session_id][:server_session]

          result_queue = Queue.new
          Thread.new do
            @transport.send_request(
              "sampling/createMessage",
              { messages: [] },
              session_id: session_id,
              parent_cancellation: cancellation,
              server_session: server_session,
              timeout: 2,
            )
          rescue => e
            result_queue.push(e)
          end

          sleep(0.1)
          # Parsing a request body keeps an invalid byte in a client's reason, and generating JSON from it raises.
          cancellation.cancel(reason: "stopped \xFF")

          error = result_queue.pop
          assert_kind_of MCP::CancelledError, error
        end

        test "send_request deregisters on_cancel hook after completion so late parent cancel is a no-op" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          io = StringIO.new
          get_request = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id })
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1)

          cancellation = MCP::Cancellation.new(request_id: "parent-x")
          server_session = @transport.instance_variable_get(:@sessions)[session_id][:server_session]

          result_queue = Queue.new
          Thread.new do
            result = @transport.send_request(
              "sampling/createMessage",
              { messages: [] },
              session_id: session_id,
              parent_cancellation: cancellation,
              server_session: server_session,
            )
            result_queue.push(result)
          end

          sleep(0.1)

          io.rewind
          data_lines = io.read.lines.select { |line| line.start_with?("data: ") }
          request_data = JSON.parse(data_lines.first.sub("data: ", ""))
          nested_request_id = request_data["id"]

          # Client responds successfully; send_request completes normally.
          client_response = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: nested_request_id, result: { role: "assistant", content: { type: "text", text: "ok" } } }.to_json,
          )
          @transport.handle_request(client_response)

          result = result_queue.pop
          assert_equal "ok", result[:content][:text]

          # Snapshot what was written to the SSE stream before late cancel.
          io.rewind
          before_cancel = io.read

          # Parent is cancelled after the nested request already completed. The hook must
          # have been deregistered, so no `notifications/cancelled` should go to the peer
          # for the already-completed nested request.
          cancellation.cancel(reason: "late")

          sleep(0.05) # Give any stray callback time to fire (none should).

          io.rewind
          after_cancel = io.read

          refute_includes after_cancel.sub(before_cancel, ""), "notifications/cancelled"
        end

        test "cancel_pending_request is no-op when a real response is already queued (race)" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          io = StringIO.new
          get_request = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id })
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1)

          result_queue = Queue.new
          Thread.new do
            result = @transport.send_request(
              "sampling/createMessage",
              { messages: [] },
              session_id: session_id,
            )
            result_queue.push(result)
          end

          sleep(0.1)

          io.rewind
          data_lines = io.read.lines.select { |line| line.start_with?("data: ") }
          request_data = JSON.parse(data_lines.first.sub("data: ", ""))
          request_id = request_data["id"]

          # Client responded first.
          client_response = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: request_id, result: { role: "assistant", content: { type: "text", text: "ok" } } }.to_json,
          )
          @transport.handle_request(client_response)

          # Cancel arrives after the response was already enqueued. Must not clobber the result.
          @transport.cancel_pending_request(request_id, reason: "late cancel")

          result = result_queue.pop
          assert_equal "ok", result[:content][:text]
        end

        test "refuses a POST reusing an in-flight request id and keeps the original stream" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport

          gate = Queue.new
          server.define_tool(name: "victim_tool") do |server_context:|
            server_context.report_progress(1, message: "first-frame")
            gate.pop
            server_context.report_progress(2, message: "second-frame")
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          session_id, server_session = start_session(transport)

          victim = transport.handle_request(colliding_tool_call(session_id, "req-1"))
          victim_stream = TestStream.new
          victim_thread = Thread.new { victim[2].call(victim_stream) }
          sleep(0.01) until server_session.lookup_in_flight("req-1")

          attacker = transport.handle_request(colliding_tool_call(session_id, "req-1"))

          assert_equal 409, attacker[0]
          assert_equal(
            JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            JSON.parse(attacker[2][0]).dig("error", "code"),
          )

          gate << :go
          victim_thread.join

          # The registration survived the refusal, so the frame emitted after it still reaches
          # the request that asked for it.
          assert_includes victim_stream.string, "first-frame"
          assert_includes victim_stream.string, "second-frame"
        end

        test "a duplicate request that passed the pre-dispatch check but lost the stream claim is not run" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport

          invocations = 0
          server.define_tool(name: "victim_tool") do |server_context:|
            invocations += 1
            server_context.report_progress(1, message: "frame-of-run-#{invocations}")
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          session_id, server_session = start_session(transport)

          # Both requests are answered before either is dispatched, so both pass the in-flight check.
          owner = transport.handle_request(colliding_tool_call(session_id, "req-1"))
          duplicate = transport.handle_request(colliding_tool_call(session_id, "req-1"))

          # Holds the owner after it claimed the request id's stream and before `Server` registers the id.
          owner_claimed = Queue.new
          resume_owner = Queue.new
          held = false
          server_session.define_singleton_method(:handle_json) do |*args, **kwargs|
            unless held
              held = true
              owner_claimed << true
              resume_owner.pop
            end
            super(*args, **kwargs)
          end

          owner_stream = TestStream.new
          owner_thread = Thread.new { owner[2].call(owner_stream) }
          owner_claimed.pop

          duplicate_stream = TestStream.new
          duplicate[2].call(duplicate_stream)

          resume_owner << true
          owner_thread.join

          assert_equal(1, invocations)
          assert_includes(owner_stream.string, "frame-of-run-1")
          assert_includes(owner_stream.string, "done")
          duplicate_error = JSON.parse(duplicate_stream.string[/^data: (.+)$/, 1])
          assert_equal("req-1", duplicate_error["id"])
          assert_equal(JsonRpcHandler::ErrorCode::INVALID_REQUEST, duplicate_error.dig("error", "code"))
        ensure
          resume_owner&.push(true)
          owner_thread&.join
        end

        test "requests in two sessions may carry the same id at the same time" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport

          started = Queue.new
          release = Queue.new
          server.define_tool(name: "victim_tool") do |server_context:|
            started << true
            release.pop
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          first_session_id, = start_session(transport)
          second_session_id, = start_session(transport)
          first = transport.handle_request(colliding_tool_call(first_session_id, "req-1"))
          second = transport.handle_request(colliding_tool_call(second_session_id, "req-1"))
          streams = [TestStream.new, TestStream.new]
          threads = [first, second].zip(streams).map { |response, stream| Thread.new { response[2].call(stream) } }
          2.times { started.pop }
          2.times { release << true }
          threads.each(&:join)

          streams.each { |stream| assert_includes(stream.string, "done") }
        ensure
          2.times { release&.push(true) }
          threads&.each(&:join)
        end

        test "a finishing request leaves a stream another request registered under the same id" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport

          gate = Queue.new
          server.define_tool(name: "victim_tool") do |server_context:|
            gate.pop
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          session_id, server_session = start_session(transport)

          victim = transport.handle_request(colliding_tool_call(session_id, "req-1"))
          victim_stream = TestStream.new
          victim_thread = Thread.new { victim[2].call(victim_stream) }
          sleep(0.01) until server_session.lookup_in_flight("req-1")

          # Stand in for a stream that won the registration in a race the pre-dispatch refusal normally prevents.
          # Finishing the other request must not unregister it.
          foreign_stream = TestStream.new
          sessions = transport.instance_variable_get(:@sessions)
          sessions[session_id][:post_request_streams]["req-1"] = foreign_stream

          gate << :go
          victim_thread.join

          assert_same foreign_stream, sessions[session_id][:post_request_streams]["req-1"]
        end

        test "a broken request-scoped stream drops only itself, even when it is not the registered one" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport

          session_id, = start_session(transport)
          sessions = transport.instance_variable_get(:@sessions)
          registered = TestStream.new
          sessions[session_id][:post_request_streams] = { "req-1" => registered }

          transport.send(:drop_broken_stream, session_id, TestStream.new, "req-1")

          assert sessions.key?(session_id), "a request-scoped failure must not tear down the session"
          assert_same registered, sessions[session_id][:post_request_streams]["req-1"]
        end

        test "allows a request id to be reused once the earlier request has finished" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport

          server.define_tool(name: "victim_tool") do |server_context:|
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          session_id, = start_session(transport)

          2.times do
            response = transport.handle_request(colliding_tool_call(session_id, "req-1"))

            assert_equal 200, response[0]
            stream = TestStream.new
            response[2].call(stream)
            assert_includes stream.string, "done"
          end
        end

        test "JSON response mode returns accepted when cancellation suppresses response" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport

          server.define_tool(name: "slow_tool") do |server_context:|
            50.times do
              break if server_context.cancelled?

              sleep(0.01)
            end

            Tool::Response.new([{ type: "text", text: "done" }])
          end

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "init",
              params: initialize_params,
            }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]
          server_session = transport.instance_variable_get(:@sessions)[session_id][:server_session]

          tool_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: "call-1",
              method: "tools/call",
              params: { name: "slow_tool", arguments: {} },
            }.to_json,
          )

          response_queue = Queue.new
          request_thread = Thread.new { response_queue.push(transport.handle_request(tool_request)) }
          sleep(0.01) until server_session.lookup_in_flight("call-1")

          cancel_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              method: MCP::Methods::NOTIFICATIONS_CANCELLED,
              params: { requestId: "call-1", reason: "user cancelled" },
            }.to_json,
          )

          cancel_response = transport.handle_request(cancel_request)
          assert_equal(202, cancel_response[0])

          response = response_queue.pop
          assert_equal(202, response[0])
          assert_empty(response[1])
          assert_empty(response[2])
        ensure
          request_thread.kill if request_thread.alive?
          transport.close
        end

        test "terminating a session with DELETE cancels its in-flight requests and suppresses their responses" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          cancellations = []
          started = Queue.new
          release = Queue.new
          define_held_tool(server, cancellations: cancellations, started: started, release: release)
          session_id, = start_session(transport)

          call = Thread.new { transport.handle_request(held_tool_call(session_id, "call-1")) }
          started.pop

          delete_response = transport.handle_request(
            create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id }),
          )

          assert_equal(200, delete_response[0])
          assert_equal([["call-1", "Session terminated"]], cancellations)

          release << true
          assert_equal(202, call.value[0])
        ensure
          release&.push(true)
          call&.join
          transport&.close
        end

        test "a request whose session is terminated with DELETE gets no error response when it then raises" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          started = Queue.new
          release = Queue.new
          server.define_tool(name: "held_tool") do |server_context:|
            started << true
            release.pop
            raise "connection reset while cleaning up"
          end
          session_id, = start_session(transport)

          call = Thread.new { transport.handle_request(held_tool_call(session_id, "call-1")) }
          started.pop
          transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id }))
          release << true

          response = call.value
          assert_equal(202, response[0])
          assert_empty(response[2])
        ensure
          release&.push(true)
          call&.join
          transport&.close
        end

        test "terminating a session cancels only the requests in flight in that session" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          cancellations = []
          started = Queue.new
          release = Queue.new
          define_held_tool(server, cancellations: cancellations, started: started, release: release)
          terminated_session_id, = start_session(transport)
          surviving_session_id, = start_session(transport)

          terminated_call = Thread.new { transport.handle_request(held_tool_call(terminated_session_id, "call-1")) }
          surviving_call = Thread.new { transport.handle_request(held_tool_call(surviving_session_id, "call-2")) }
          2.times { started.pop }

          transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => terminated_session_id }))

          assert_equal([["call-1", "Session terminated"]], cancellations)

          2.times { release << true }
          response = surviving_call.value
          assert_equal(200, response[0])
          assert_equal("done", JSON.parse(response[2].first).dig("result", "content", 0, "text"))
        ensure
          2.times { release&.push(true) }
          terminated_call&.join
          surviving_call&.join
          transport&.close
        end

        test "an SSE request whose session is terminated before its body runs does not run its tool" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport
          invocations = 0
          server.define_tool(name: "effect") do |server_context:|
            invocations += 1
            Tool::Response.new([{ type: "text", text: "done" }])
          end
          session_id, = start_session(transport)

          status, _, body = transport.handle_request(effect_tool_call(session_id, "call-1"))
          transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id }))
          stream = TestStream.new
          body.call(stream)

          assert_equal(200, status)
          assert_equal(0, invocations)
          assert_empty(stream.string)
        ensure
          transport&.close
        end

        test "a JSON request whose session is terminated before it registers does not run its tool" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          invocations = 0
          server.define_tool(name: "effect") do |server_context:|
            invocations += 1
            Tool::Response.new([{ type: "text", text: "done" }])
          end
          session_id, server_session = start_session(transport)
          looked_up = Queue.new
          resume = Queue.new
          # Holds the request after the transport has looked its session up and before `Server` registers it,
          # which is where a `DELETE` from another connection can land.
          server_session.define_singleton_method(:handle_json) do |*args, **kwargs|
            looked_up << true
            resume.pop
            super(*args, **kwargs)
          end

          call = Thread.new { transport.handle_request(effect_tool_call(session_id, "call-1")) }
          looked_up.pop
          transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id }))
          resume << true

          assert_equal(202, call.value[0])
          assert_equal(0, invocations)
        ensure
          resume&.push(true)
          call&.join
          transport&.close
        end

        [false, true].each do |json_response|
          test "a request whose session is terminated after its session check is refused, not run (json_response: #{json_response})" do
            server = Server.new(name: "test", tools: [], prompts: [], resources: [])
            transport = StreamableHTTPTransport.new(server, enable_json_response: json_response)
            server.transport = transport
            invocations = 0
            server.define_tool(name: "effect") do |server_context:|
              invocations += 1
              Tool::Response.new([{ type: "text", text: "done" }])
            end
            session_id, = start_session(transport)
            checked, resume = hold_after_session_check(transport, :validate_and_touch_session)

            call = Thread.new { transport.handle_request(effect_tool_call(session_id, "call-1")) }
            checked.pop
            transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id }))
            resume << true
            status, _, body = call.value

            assert_equal(404, status)
            assert_equal(0, invocations)
            assert_equal("Session not found", JSON.parse(body.first).dig("error", "message"))
          ensure
            resume&.push(true)
            call&.join
            transport&.close
          end
        end

        test "a notification whose session is terminated after its session check is refused, not run" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport
          deliveries = 0
          server.define_custom_method(method_name: "notifications/custom") do |_params|
            deliveries += 1
            nil
          end
          session_id, = start_session(transport)
          checked, resume = hold_after_session_check(transport, :session_active?)

          notification = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "notifications/custom", params: {} }.to_json,
          )
          call = Thread.new { transport.handle_request(notification) }
          checked.pop
          transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id }))
          resume << true

          assert_equal(404, call.value[0])
          assert_equal(0, deliveries)
        ensure
          resume&.push(true)
          call&.join
          transport&.close
        end

        test "every other path that removes a session cancels the requests in flight in it" do
          attach_get_stream = ->(transport, session_id) do
            TestStream.new.tap { |stream| transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = stream }
          end

          removals = {
            "closing the transport" => ->(transport, _session_id) { transport.close },
            "a failed write to its GET stream" => ->(transport, session_id) do
              transport.send(:drop_broken_stream, session_id, attach_get_stream.call(transport, session_id), nil)
            end,
          }

          removals.each do |removal, remove_session|
            server = Server.new(name: "test", tools: [], prompts: [], resources: [])
            transport = StreamableHTTPTransport.new(server, enable_json_response: true)
            server.transport = transport
            cancellations = []
            started = Queue.new
            release = Queue.new
            define_held_tool(server, cancellations: cancellations, started: started, release: release)
            session_id, = start_session(transport)

            call = Thread.new { transport.handle_request(held_tool_call(session_id, "call-1")) }
            started.pop

            remove_session.call(transport, session_id)

            assert_equal([["call-1", "Session terminated"]], cancellations, "session removed by #{removal}")
          ensure
            release.push(true)
            call.join
            transport.close
          end
        end

        test "a session whose request around_request refused expires like any other" do
          configuration = MCP::Configuration.new
          configuration.around_request = ->(data, &request_handler) do
            raise "refused by the hook" if data[:method] == Methods::TOOLS_CALL

            request_handler.call
          end
          server = Server.new(name: "test", tools: [], prompts: [], resources: [], configuration: configuration)
          transport = StreamableHTTPTransport.new(server, enable_json_response: true, session_idle_timeout: 60, max_sessions: 1)
          server.transport = transport
          initialize_request = -> do
            create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json" },
              { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
            )
          end

          session_id = transport.handle_request(initialize_request.call)[1]["mcp-session-id"]
          refused = transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: "call-1", method: "tools/call", params: { name: "any", arguments: {} } }.to_json,
          ))
          server_session = transport.instance_variable_get(:@sessions)[session_id][:server_session]

          assert_equal JsonRpcHandler::ErrorCode::INTERNAL_ERROR, JSON.parse(refused[2][0]).dig("error", "code")
          assert_nil server_session.lookup_in_flight("call-1")

          # The session was last active, and its last request finished, longer ago than the timeout allows.
          transport.instance_variable_get(:@sessions)[session_id][:last_active_at] -= 61
          server_session.instance_variable_set(:@last_request_finished_at, server_session.in_flight_activity.last - 61)
          transport.send(:reap_expired_sessions)

          refute transport.instance_variable_get(:@sessions).key?(session_id)
          assert_equal 200, transport.handle_request(initialize_request.call)[0]
        ensure
          transport&.close
        end

        test "a session with a request in flight does not expire, whichever path checks it" do
          session_post = ->(session_id, body) do
            create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id }, body.to_json)
          end

          checks = {
            "the reaper" => ->(transport, _session_id) { transport.send(:reap_expired_sessions) },
            "a request" => ->(transport, session_id) do
              transport.handle_request(session_post.call(session_id, { jsonrpc: "2.0", id: "ping-1", method: "ping" }))
            end,
            "a notification" => ->(transport, session_id) do
              transport.handle_request(session_post.call(session_id, { jsonrpc: "2.0", method: "notifications/initialized" }))
            end,
            "a notification sent to it" => ->(transport, session_id) do
              transport.send_notification("notifications/message", { level: "info", data: "late" }, session_id: session_id)
            end,
            "a broadcast" => ->(transport, session_id) do
              transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = TestStream.new
              transport.send_notification(Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED)
            end,
            "an initialize looking for a slot to reclaim" => ->(transport, _session_id) do
              transport.handle_request(
                create_rack_request(
                  "POST",
                  "/",
                  { "CONTENT_TYPE" => "application/json" },
                  { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
                ),
              )
            end,
          }

          checks.each do |check, run_check|
            server = Server.new(name: "test", tools: [], prompts: [], resources: [])
            transport = StreamableHTTPTransport.new(server, enable_json_response: true, session_idle_timeout: 60, max_sessions: 1)
            server.transport = transport
            cancellations = []
            started = Queue.new
            release = Queue.new
            define_held_tool(server, cancellations: cancellations, started: started, release: release)
            session_id, = start_session(transport)

            call = Thread.new { transport.handle_request(held_tool_call(session_id, "call-1")) }
            started.pop

            # The request started longer ago than the timeout allows, and is still running.
            transport.instance_variable_get(:@sessions)[session_id][:last_active_at] -= 61
            checked = run_check.call(transport, session_id)

            assert_empty(cancellations, "session checked by #{check}")
            # The only slot is taken by a session that is not idle, so nothing is reclaimed for the newcomer.
            assert_equal(503, checked[0]) if check == "an initialize looking for a slot to reclaim"

            release << true
            response = call.value
            assert_equal(200, response[0], "session checked by #{check}")
            assert_equal("done", JSON.parse(response[2].first).dig("result", "content", 0, "text"))
          ensure
            release.push(true)
            call.join
            transport.close
          end
        end

        test "a session is released in full when cancelling one of its requests raises" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          cancellations = []
          started = Queue.new
          release = Queue.new

          server.define_tool(name: "failing_hook") do |server_context:|
            server_context.cancellation.on_cancel { raise "hook failed" }
            started << true
            release.pop

            Tool::Response.new([{ type: "text", text: "done" }])
          end

          define_held_tool(server, cancellations: cancellations, started: started, release: release)

          session_id, = start_session(transport)
          stream = TestStream.new
          session = transport.instance_variable_get(:@sessions)[session_id]
          session[:get_sse_stream] = stream
          waiting = Queue.new
          transport.instance_variable_get(:@pending_responses)["server-request-1"] = { queue: waiting, session_id: session_id }
          session_request = ->(method, body = nil) do
            create_rack_request(method, "/", { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id }, body&.to_json)
          end

          # The request whose hook fails registers first, so it is the first one cancelled.
          calls = [
            Thread.new do
              transport.handle_request(session_request.call("POST", { jsonrpc: "2.0", id: "call-1", method: "tools/call", params: { name: "failing_hook", arguments: {} } }))
            end,
          ]
          started.pop
          calls << Thread.new { transport.handle_request(held_tool_call(session_id, "call-2")) }
          started.pop

          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(_error, _context) { raise "reporter failed" }
          error = assert_raises(RuntimeError) { transport.handle_request(session_request.call("DELETE")) }
          MCP.configuration.exception_reporter = original_reporter

          assert_equal "reporter failed", error.message
          assert_equal [["call-2", StreamableHTTPTransport::SESSION_TERMINATED_REASON]], cancellations
          assert_equal :session_closed, waiting.pop(true)
          assert_raises(IOError) { stream.write("after the session ended") }
          refute transport.instance_variable_get(:@sessions).key?(session_id)
        ensure
          MCP.configuration.exception_reporter = original_reporter if original_reporter
          2.times { release&.push(true) }
          calls&.each(&:join)
          transport&.close
        end

        test "sessions that end together are all released when cancelling a request of the first raises" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          cancellations = []
          started = Queue.new
          release = Queue.new
          server.define_tool(name: "failing_hook") do |server_context:|
            server_context.cancellation.on_cancel { raise "hook failed" }
            started << true
            release.pop

            Tool::Response.new([{ type: "text", text: "done" }])
          end
          define_held_tool(server, cancellations: cancellations, started: started, release: release)
          first_session_id, = start_session(transport)
          second_session_id, = start_session(transport)
          streams = [first_session_id, second_session_id].map do |session_id|
            transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = TestStream.new
          end

          # The session whose hook fails was created first, so it is the first one released.
          calls = [
            Thread.new do
              transport.handle_request(create_rack_request(
                "POST",
                "/",
                { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => first_session_id },
                { jsonrpc: "2.0", id: "call-1", method: "tools/call", params: { name: "failing_hook", arguments: {} } }.to_json,
              ))
            end,
          ]
          started.pop
          calls << Thread.new { transport.handle_request(held_tool_call(second_session_id, "call-2")) }
          started.pop

          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(_error, _context) { raise "reporter failed" }
          error = assert_raises(RuntimeError) { transport.close }
          MCP.configuration.exception_reporter = original_reporter

          assert_equal "reporter failed", error.message
          assert_equal [["call-2", StreamableHTTPTransport::SESSION_TERMINATED_REASON]], cancellations
          streams.each { |stream| assert_raises(IOError) { stream.write("after the sessions ended") } }
          assert_empty transport.instance_variable_get(:@sessions)
        ensure
          MCP.configuration.exception_reporter = original_reporter if original_reporter
          2.times { release&.push(true) }
          calls&.each(&:join)
          transport&.close
        end

        test "a session's idle time counts from the end of its last request" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true, session_idle_timeout: 60)
          server.transport = transport
          started = Queue.new
          release = Queue.new
          define_held_tool(server, cancellations: [], started: started, release: release)
          session_id, server_session = start_session(transport)
          sessions = transport.instance_variable_get(:@sessions)

          call = Thread.new { transport.handle_request(held_tool_call(session_id, "call-1")) }
          started.pop
          sessions[session_id][:last_active_at] -= 61
          release << true
          assert_equal(200, call.value[0])

          transport.send(:reap_expired_sessions)
          assert(sessions.key?(session_id), "the request has only just finished")

          finished_at = server_session.instance_variable_get(:@last_request_finished_at)
          server_session.instance_variable_set(:@last_request_finished_at, finished_at - 61)
          sessions[session_id][:last_active_at] = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          transport.send(:reap_expired_sessions)
          assert(sessions.key?(session_id), "touched after the request finished")

          sessions[session_id][:last_active_at] -= 61
          transport.send(:reap_expired_sessions)
          refute(sessions.key?(session_id), "idle for longer than the timeout since both")
        ensure
          release.push(true)
          call.join
          transport.close
        end

        test "a session stays while one of two overlapping requests is still in flight" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true, session_idle_timeout: 60)
          server.transport = transport
          started = Queue.new
          first_release = Queue.new
          second_release = Queue.new
          releases = { "call-1" => first_release, "call-2" => second_release }
          server.define_tool(name: "held_tool") do |server_context:|
            started << true
            releases.fetch(server_context.cancellation.request_id).pop

            Tool::Response.new([{ type: "text", text: "done" }])
          end
          session_id, server_session = start_session(transport)
          sessions = transport.instance_variable_get(:@sessions)

          first = Thread.new { transport.handle_request(held_tool_call(session_id, "call-1")) }
          second = Thread.new { transport.handle_request(held_tool_call(session_id, "call-2")) }
          2.times { started.pop }
          first_release << true
          assert_equal(200, first.value[0])

          # Both the last touch and the end of the first request are older than the timeout; the second request still runs.
          sessions[session_id][:last_active_at] -= 61
          finished_at = server_session.instance_variable_get(:@last_request_finished_at)
          server_session.instance_variable_set(:@last_request_finished_at, finished_at - 61)
          transport.send(:reap_expired_sessions)
          assert(sessions.key?(session_id))

          second_release << true
          assert_equal(200, second.value[0])
        ensure
          first_release.push(true)
          second_release.push(true)
          first.join
          second.join
          transport.close
        end

        test "cancellation hooks of a terminated session's requests run outside the transport lock" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server, enable_json_response: true)
          server.transport = transport
          started = Queue.new
          release = Queue.new
          define_held_tool(server, cancellations: [], started: started, release: release)
          session_id, server_session = start_session(transport)

          call = Thread.new { transport.handle_request(held_tool_call(session_id, "call-1")) }
          started.pop

          # A hook may call back into the transport (to log, or to tell the peer about a nested request),
          # which would raise on the non-reentrant lock if the hook ran while the session was being removed under it.
          mutex = transport.instance_variable_get(:@mutex)
          lock_held = []
          server_session.lookup_in_flight("call-1").on_cancel { lock_held << mutex.owned? }

          transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id }))

          assert_equal([false], lock_held)
        ensure
          release&.push(true)
          call&.join
          transport&.close
        end

        test "a request reaching a session while its termination is held up closing a stalled stream does not run its tool" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport
          invocations = 0
          server.define_tool(name: "effect") do |server_context:|
            invocations += 1
            Tool::Response.new([{ type: "text", text: "done" }])
          end
          session_id, = start_session(transport)
          stalled = StalledCloseStream.new
          transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = stalled

          _, _, body = transport.handle_request(effect_tool_call(session_id, "call-1"))
          delete = Thread.new { transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id })) }
          stalled.closing.pop
          stream = TestStream.new
          body.call(stream)

          assert_equal(0, invocations)
          assert_empty(stream.string)
        ensure
          stalled&.release&.push(true)
          delete&.join
          transport&.close
        end

        test "a request waiting on a server-to-client request when its session is terminated ends cancelled" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport
          raised = []
          server.define_tool(name: "asker") do |server_context:|
            server_context.create_form_elicitation(message: "Who?", requested_schema: { type: "object", properties: {} })
            Tool::Response.new([{ type: "text", text: "answered" }])
          rescue => e
            raised << [e.class, server_context.cancelled?]
            raise
          end
          recorded = nil
          server.configuration.instrumentation_callback = ->(data) { recorded = data if data[:method] == "tools/call" }
          session_id, server_session = start_session(transport)
          server_session.store_client_info(client: { name: "test" }, capabilities: { elicitation: { form: {} } })
          stalled = StalledCloseStream.new
          transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = stalled

          _, _, body = transport.handle_request(
            create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
              { jsonrpc: "2.0", id: "call-1", method: "tools/call", params: { name: "asker", arguments: {} } }.to_json,
            ),
          )
          call = Thread.new { body.call(TestStream.new) }
          sleep(0.01) until transport.instance_variable_get(:@pending_responses).any?
          delete = Thread.new { transport.handle_request(create_rack_request("DELETE", "/", { "HTTP_MCP_SESSION_ID" => session_id })) }
          stalled.closing.pop
          call.join

          assert_equal([[CancelledError, true]], raised)
          assert(recorded[:cancelled])
          assert_equal("Session terminated", recorded[:cancellation_reason])
        ensure
          stalled&.release&.push(true)
          call&.join
          delete&.join
          transport&.close
        end

        test "sessions ending together are all cancelled before the streams of any of them are closed" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport
          cancellations = Queue.new
          started = Queue.new
          release = Queue.new
          define_held_tool(server, cancellations: cancellations, started: started, release: release)
          first_session_id, = start_session(transport)
          second_session_id, = start_session(transport)
          stalled = StalledCloseStream.new
          transport.instance_variable_get(:@sessions)[first_session_id][:get_sse_stream] = stalled

          _, _, body = transport.handle_request(held_tool_call(second_session_id, "call-1"))
          call = Thread.new { body.call(TestStream.new) }
          closing = nil
          # The deadline turns a step that never comes, such as a cancellation waiting for the first session's close,
          # into a failure instead of a hang.
          cancelled = Timeout.timeout(2) do
            started.pop
            closing = Thread.new { transport.close }
            stalled.closing.pop
            cancellations.pop
          end

          assert_equal(["call-1", "Session terminated"], cancelled)
          assert_predicate(closing, :alive?)
        ensure
          stalled&.release&.push(true)
          release&.push(true)
          [call, closing].compact.each { |thread| thread.join(2) || thread.kill }
        end

        test "the streams of sessions ending together are closed even when ending their requests fails" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)
          server.transport = transport
          first_session_id, first_session = start_session(transport)
          second_session_id, = start_session(transport)
          sessions = transport.instance_variable_get(:@sessions)
          streams = [first_session_id, second_session_id].map { |session_id| sessions[session_id][:get_sse_stream] = TestStream.new }
          first_session.stubs(:cancel_all_incoming).raises(RuntimeError, "boom")

          error = assert_raises(RuntimeError) { transport.close }

          assert_equal("boom", error.message)
          assert(streams.all? { |stream| stream.instance_variable_get(:@closed) })
        end

        test "send_request raises on error response from client" do
          # Create session.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect SSE.
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1) # Give the stream time to set up.

          error_queue = Queue.new
          Thread.new do
            @transport.send_request("sampling/createMessage", { messages: [] }, session_id: session_id)
          rescue => e
            error_queue.push(e)
          end

          sleep(0.1) # Wait for the request to be sent.

          # Get request ID from stream.
          io.rewind
          data_lines = io.read.lines.select { |line| line.start_with?("data: ") }
          request_data = JSON.parse(data_lines.first.sub("data: ", ""))
          request_id = request_data["id"]

          # Send error response.
          error_response = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: request_id,
              error: { code: -1, message: "User rejected" },
            }.to_json,
          )
          @transport.handle_request(error_response)

          error = error_queue.pop
          assert_kind_of StandardError, error
          assert_equal("Client returned an error for sampling/createMessage request (code: -1): User rejected", error.message)
        end

        test "send_request returns a client result that has an error member as the result" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = @transport.handle_request(init_request)[1]["mcp-session-id"]

          io = StringIO.new
          get_request = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id })
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1) # Give the stream time to set up.

          results = [{ error: 5 }, { error: nil }, { error: { code: 1, message: "m" } }, { roots: [], error: "x" }]
          results.each_with_index do |result, index|
            outcome = Queue.new
            Thread.new do
              outcome.push(@transport.send_request("roots/list", nil, session_id: session_id, timeout: 2))
            rescue => e
              outcome.push(e)
            end

            sleep(0.1) # Wait for the request to be sent.

            io.rewind
            data_lines = io.read.lines.select { |line| line.start_with?("data: ") }
            request_id = JSON.parse(data_lines[index].sub("data: ", ""))["id"]

            reply = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
              { jsonrpc: "2.0", id: request_id, result: result }.to_json,
            )
            status, = @transport.handle_request(reply)

            assert_equal(202, status, "result: #{result.inspect}")
            assert_equal(result, outcome.pop, "result: #{result.inspect}")
          end
        end

        test "send_request raises on a client error response whose error member is not an object" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = @transport.handle_request(init_request)[1]["mcp-session-id"]

          io = StringIO.new
          get_request = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id })
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1) # Give the stream time to set up.

          ["bad", nil, [], 123].each_with_index do |malformed_error, index|
            error_queue = Queue.new
            Thread.new do
              @transport.send_request("sampling/createMessage", { messages: [] }, session_id: session_id, timeout: 2)
            rescue => e
              error_queue.push(e)
            end

            sleep(0.1) # Wait for the request to be sent.

            io.rewind
            data_lines = io.read.lines.select { |line| line.start_with?("data: ") }
            request_id = JSON.parse(data_lines[index].sub("data: ", ""))["id"]

            error_response = create_rack_request(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_MCP_SESSION_ID" => session_id,
              },
              { jsonrpc: "2.0", id: request_id, error: malformed_error }.to_json,
            )
            status, = @transport.handle_request(error_response)

            assert_equal(202, status, "error: #{malformed_error.inspect}")
            error = error_queue.pop
            assert_instance_of(StandardError, error, "error: #{malformed_error.inspect}")
            assert_equal("Client returned an error for sampling/createMessage request (code: ): ", error.message)
          end
        end

        test "send_request unblocks when session is cleaned up" do
          # Create session.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect SSE.
          io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = @transport.handle_request(get_request)
          response[2].call(io) if response[2].is_a?(Proc)

          sleep(0.1) # Give the stream time to set up.

          error_queue = Queue.new
          Thread.new do
            @transport.send_request("sampling/createMessage", { messages: [] }, session_id: session_id)
          rescue => e
            error_queue.push(e)
          end

          sleep(0.1) # Wait for the request to be sent.

          # Delete the session to trigger cleanup (simulates client disconnect).
          delete_request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          @transport.handle_request(delete_request)

          error = error_queue.pop
          assert_kind_of RuntimeError, error
          assert_equal("SSE session closed while waiting for sampling/createMessage response.", error.message)
        end

        test "send_request sends via POST response stream even with GET SSE connected" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Connect GET SSE.
          get_io = StringIO.new
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          get_response = @transport.handle_request(get_request)
          get_response[2].call(get_io) if get_response[2].is_a?(Proc)
          sleep(0.1)

          # Set up sampling capability for the session.
          @transport.instance_variable_get(:@sessions)[session_id][:server_session]
            .store_client_info(client: { name: "test" }, capabilities: { sampling: {} })

          # Define a tool that calls create_sampling_message.
          sampling_tool = MCP::Tool.define(
            name: "sampling_tool",
            input_schema: { properties: { prompt: { type: "string" } }, required: ["prompt"] },
          ) do |prompt:, server_context:|
            result = server_context.create_sampling_message(
              messages: [{ role: "user", content: { type: "text", text: prompt } }],
              max_tokens: 100,
            )
            MCP::Tool::Response.new([{ type: "text", text: result[:content][:text] }])
          end
          @server.tools[sampling_tool.name_value] = sampling_tool

          # Send tools/call via POST (GET SSE is connected).
          tool_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: "tool-1",
              method: "tools/call",
              params: { name: "sampling_tool", arguments: { prompt: "Hello" } },
            }.to_json,
          )

          post_stream = TestStream.new
          result_queue = Queue.new
          Thread.new do
            response = @transport.handle_request(tool_request)
            response[2].call(post_stream)
            result_queue.push(:done)
          end

          sleep(0.2)

          # Sampling request should be in POST response stream, not GET SSE.
          output = post_stream.string
          data_lines = output.lines.select { |line| line.start_with?("data: ") }
          sampling_request = JSON.parse(data_lines.first.sub("data: ", ""))
          assert_equal "sampling/createMessage", sampling_request["method"]

          # GET SSE should NOT have the sampling request.
          get_io.rewind
          refute_includes get_io.read, "sampling/createMessage"

          # Simulate client sending sampling result via POST.
          client_response = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: sampling_request["id"],
              result: { role: "assistant", content: { type: "text", text: "Hi from LLM" } },
            }.to_json,
          )
          @transport.handle_request(client_response)

          result_queue.pop

          tool_response_lines = post_stream.string.lines.select { |line| line.start_with?("data: ") }
          tool_response = JSON.parse(tool_response_lines.last.sub("data: ", ""))
          assert_equal "tool-1", tool_response["id"]
          assert_includes tool_response["result"]["content"].first["text"], "Hi from LLM"
        end

        test "send_request sends via POST response stream when no GET SSE stream" do
          # Create session without connecting GET SSE.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Set up sampling capability for the session.
          @transport.instance_variable_get(:@sessions)[session_id][:server_session]
            .store_client_info(client: { name: "test" }, capabilities: { sampling: {} })

          # Define a tool that calls create_sampling_message.
          sampling_tool = MCP::Tool.define(
            name: "sampling_tool",
            input_schema: { properties: { prompt: { type: "string" } }, required: ["prompt"] },
          ) do |prompt:, server_context:|
            result = server_context.create_sampling_message(
              messages: [{ role: "user", content: { type: "text", text: prompt } }],
              max_tokens: 100,
            )
            MCP::Tool::Response.new([{ type: "text", text: result[:content][:text] }])
          end
          @server.tools[sampling_tool.name_value] = sampling_tool

          # Send tools/call via POST (no GET SSE stream).
          tool_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: "tool-1",
              method: "tools/call",
              params: { name: "sampling_tool", arguments: { prompt: "Hello" } },
            }.to_json,
          )

          # Process in background since handle_request blocks until tool completes.
          post_stream = TestStream.new
          result_queue = Queue.new
          Thread.new do
            response = @transport.handle_request(tool_request)
            response[2].call(post_stream)
            result_queue.push(:done)
          end

          sleep(0.2) # Wait for the tool to start and send sampling request.

          # Read the sampling request from the POST response stream.
          output = post_stream.string
          data_lines = output.lines.select { |line| line.start_with?("data: ") }
          sampling_request = JSON.parse(data_lines.first.sub("data: ", ""))
          assert_equal "sampling/createMessage", sampling_request["method"]

          # Simulate client sending sampling result via POST.
          client_response = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            {
              jsonrpc: "2.0",
              id: sampling_request["id"],
              result: { role: "assistant", content: { type: "text", text: "Hi from LLM" } },
            }.to_json,
          )
          @transport.handle_request(client_response)

          result_queue.pop # Wait for tool to complete.

          # Verify the tool result was written to the POST response stream.
          tool_response_lines = post_stream.string.lines.select { |line| line.start_with?("data: ") }
          tool_response = JSON.parse(tool_response_lines.last.sub("data: ", ""))
          assert_equal "tool-1", tool_response["id"]
          assert_includes tool_response["result"]["content"].first["text"], "Hi from LLM"
        end

        test "send_notification uses POST response stream when no GET SSE stream" do
          # Create session without connecting GET SSE.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Define a tool that sends a notification during execution.
          notification_sent = Queue.new
          slow_tool = MCP::Tool.define(
            name: "slow_tool",
          ) do |server_context:|
            server_context.notify_log_message(data: "test log", level: "info")
            notification_sent.push(true)
            MCP::Tool::Response.new([{ type: "text", text: "done" }])
          end
          @server.tools[slow_tool.name_value] = slow_tool

          # Configure logging so notifications are sent.
          @transport.instance_variable_get(:@sessions)[session_id][:server_session]
            .configure_logging(MCP::LoggingMessageNotification.new(level: "debug"))

          # Send tools/call via POST (no GET SSE stream).
          post_stream = TestStream.new
          result_queue = Queue.new
          Thread.new do
            request = create_rack_request(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_MCP_SESSION_ID" => session_id,
              },
              {
                jsonrpc: "2.0",
                id: "tool-1",
                method: "tools/call",
                params: { name: "slow_tool", arguments: {} },
              }.to_json,
            )
            response = @transport.handle_request(request)
            response[2].call(post_stream)
            result_queue.push(:done)
          end

          notification_sent.pop # Wait for tool to send notification.
          result_queue.pop

          # Verify notification was written to the POST response stream.
          assert_includes post_stream.string, "notifications/message"
          assert_includes post_stream.string, "test log"
        end

        test "progress notification uses POST response stream when no GET SSE stream" do
          # Create session without connecting GET SSE.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Define a tool that reports progress during execution.
          progress_reported = Queue.new
          progress_tool = MCP::Tool.define(
            name: "progress_tool",
          ) do |server_context:|
            server_context.report_progress(50, total: 100, message: "halfway")
            progress_reported.push(true)
            MCP::Tool::Response.new([{ type: "text", text: "done" }])
          end
          @server.tools[progress_tool.name_value] = progress_tool

          # Send tools/call via POST (no GET SSE stream) with a progress token.
          post_stream = TestStream.new
          result_queue = Queue.new
          Thread.new do
            request = create_rack_request(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_MCP_SESSION_ID" => session_id,
              },
              {
                jsonrpc: "2.0",
                id: "tool-1",
                method: "tools/call",
                params: { name: "progress_tool", arguments: {}, _meta: { progressToken: "token-1" } },
              }.to_json,
            )
            response = @transport.handle_request(request)
            response[2].call(post_stream)
            result_queue.push(:done)
          end

          progress_reported.pop
          result_queue.pop

          # Verify progress notification was written to the POST response stream.
          assert_includes post_stream.string, "notifications/progress"
          assert_includes post_stream.string, "token-1"
        end

        test "POST notifications/initialized returns 202 with no body" do
          # Create a session first (optional for notification, but keep consistent with flow)
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          notif_request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: MCP::Methods::NOTIFICATIONS_INITIALIZED }.to_json,
          )

          response = @transport.handle_request(notif_request)
          assert_equal 202, response[0]
          assert_equal({}, response[1])
          assert_equal([], response[2])
        end

        test "expired session returns 404 on GET request" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)

          # Create a session
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]
          assert(session_id)

          # Session should now be expired (timeout is 0)
          sleep(0.01)

          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = transport.handle_request(get_request)
          assert_equal(404, response[0])

          body = JSON.parse(response[2][0])
          assert_equal("Session not found", body["error"]["message"])
        ensure
          transport.close
        end

        test "expired session returns 404 on POST request" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)

          # Create a session
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Session should now be expired (timeout is 0)
          sleep(0.01)

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )

          response = transport.handle_request(request)
          assert_equal(404, response[0])

          body = JSON.parse(response[2][0])
          assert_equal("Session not found", body["error"]["message"])
        ensure
          transport.close
        end

        test "session_idle_timeout: nil disables session expiry" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: nil)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Make a request - session should still be valid
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )

          response = transport.handle_request(request)
          assert_equal(200, response[0])
        ensure
          transport.close
        end

        test "session within timeout period remains valid" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 3600)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )

          response = transport.handle_request(request)
          assert_equal(200, response[0])
        ensure
          transport.close
        end

        test "session activity resets the idle timeout" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.5)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Send requests every 0.2s to keep the session alive.
          # Total elapsed time (~0.6s) exceeds timeout (0.5s), but each request
          # resets the idle timer so the session remains valid.
          3.times do
            sleep(0.2)
            request = create_rack_request(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_MCP_SESSION_ID" => session_id,
              },
              { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
            )
            response = transport.handle_request(request)
            assert_equal(200, response[0])
          end
        ensure
          transport.close
        end

        test "reaper thread cleans up expired sessions" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]
          assert(session_id)

          # Wait for session to expire
          sleep(0.02)

          # Manually trigger reaper since the background thread runs on 60s interval
          transport.send(:reap_expired_sessions)

          # Session should have been reaped
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          )
          response = transport.handle_request(get_request)
          assert_equal(404, response[0])
        ensure
          transport.close
        end

        test "reaper thread cleans up expired sessions and POST returns 404" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Wait for the session to exceed the idle timeout (0.01s)
          sleep(0.02)
          transport.send(:reap_expired_sessions)

          # POST to a reaped session should also return 404
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )
          response = transport.handle_request(request)
          assert_equal(404, response[0])

          body = JSON.parse(response[2][0])
          assert_equal("Session not found", body["error"]["message"])
        ensure
          transport.close
        end

        test "reap_expired_sessions closes stream outside mutex" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Replace the stream with one that verifies mutex is NOT held during close.
          mutex = transport.instance_variable_get(:@mutex)
          closed_outside_mutex = false
          mock_stream = Object.new
          mock_stream.define_singleton_method(:close) do
            # If stream.close runs outside the mutex, try_lock succeeds.
            if mutex.try_lock
              closed_outside_mutex = true
              mutex.unlock
            end
          end
          transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = mock_stream

          sleep(0.02) # Wait for session to expire.

          transport.send(:reap_expired_sessions)

          assert(closed_outside_mutex, "Stream should be closed outside the mutex")
          assert_empty(transport.instance_variable_get(:@sessions))
        ensure
          transport.close
        end

        test "close stops the reaper thread" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 3600)
          reaper_thread = transport.instance_variable_get(:@reaper_thread)
          assert reaper_thread
          assert reaper_thread.alive?

          transport.close

          sleep(0.01)
          refute reaper_thread.alive?
          assert_nil transport.instance_variable_get(:@reaper_thread)
        end

        test "close lets a reap in progress finish closing the streams of the sessions it removed" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init_request)[1]["mcp-session-id"]

          # A stream whose close blocks until released stands in for a reap caught between removing the session and closing its stream.
          entered = Queue.new
          release = Queue.new
          closed = false
          blocking_stream = Object.new
          blocking_stream.define_singleton_method(:close) do
            entered << :closing
            release.pop
            closed = true
          end
          transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = blocking_stream

          sleep(0.02) # Wait for the session to expire.

          # Wake the reaper ahead of its interval; it removes the expired session and blocks inside the close.
          assert wake_reaper_until(transport) { !entered.empty? }, "the reaper did not reach the stream's close"
          assert_empty transport.instance_variable_get(:@sessions)

          closer = Thread.new { transport.close }

          refute closer.join(0.1), "close returned while the reaper was still closing a stream"

          release << :go

          assert closer.join(2), "close did not return once the reaper had finished"
          assert closed, "the stream of the reaped session was never closed"
          assert_nil transport.instance_variable_get(:@reaper_thread)
        ensure
          release << :go
          transport.close
        end

        test "close tears the transport down even when the reaper died with an exception" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 3600)
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init_request)[1]["mcp-session-id"]
          stream = StringIO.new
          transport.send(:store_stream_for_session, session_id, stream)

          # A reap that raises, met by an exception reporter that raises as well, ends the reaper thread with an exception,
          # which `Thread#join` would re-raise.
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(_error, _context) { raise "reporter failed" }
          transport.define_singleton_method(:reap_expired_sessions) { raise "reap failed" }
          reaper_thread = transport.instance_variable_get(:@reaper_thread)
          reaper_thread.report_on_exception = false

          assert wake_reaper_until(transport) { !reaper_thread.alive? }, "the reaper did not die"
          assert_raises(RuntimeError) { reaper_thread.join }

          transport.close

          assert_nil transport.instance_variable_get(:@reaper_thread)
          assert_empty transport.instance_variable_get(:@sessions)
          assert stream.closed?
        ensure
          MCP.configuration.exception_reporter = original_reporter if original_reporter
          transport.close
        end

        test "close kills a reaper still closing a stream once the join timed out" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init_request)[1]["mcp-session-id"]

          # A stream whose close never returns while the test runs; the join is made to time out at once instead of after
          # its interval.
          entered = Queue.new
          never = Queue.new
          stuck_stream = Object.new
          stuck_stream.define_singleton_method(:close) do
            entered << :closing
            never.pop
          end
          transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = stuck_stream

          sleep(0.02) # Wait for the session to expire.

          assert wake_reaper_until(transport) { !entered.empty? }, "the reaper did not reach the stream's close"

          reaper_thread = transport.instance_variable_get(:@reaper_thread)
          reaper_thread.stubs(:join).returns(nil)
          closer = Thread.new { transport.close }

          assert closer.join(2), "close did not return after the join timed out"
          assert wait_until_thread_dead(reaper_thread), "the reaper was not killed"
          assert_nil transport.instance_variable_get(:@reaper_thread)
          assert_empty transport.instance_variable_get(:@sessions)
        ensure
          # A failure would otherwise leave the reaper stuck in the close, and the closer with it; releasing the close
          # also keeps the final `transport.close` from blocking on a stream still registered when an early step failed.
          never&.close
          reaper_thread&.kill
          closer&.kill
          transport.close
        end

        test "close called from inside a reap tears the transport down and lets the reaper finish" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init_request)[1]["mcp-session-id"]
          listen_io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)

          # A host closing the transport from a stream's close hook puts `close` on the reaper thread.
          closing_stream = Object.new
          closing_stream.define_singleton_method(:close) { transport.close }
          transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = closing_stream
          reaper_thread = transport.instance_variable_get(:@reaper_thread)

          sleep(0.02) # Wait for the session to expire.

          assert wake_reaper_until(transport) { !reaper_thread.alive? }, "the reaper did not end"
          reaper_thread.join # Re-raises an exception the reaper died with.

          assert_empty transport.instance_variable_get(:@listen_subscriptions), "the listen teardown did not run"
          assert_predicate listen_io, :closed?
          assert_empty transport.instance_variable_get(:@sessions)
          assert_nil transport.instance_variable_get(:@reaper_thread)
        ensure
          transport.close
        end

        test "reaper thread is not started when session_idle_timeout is nil" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: nil)
          assert_nil(transport.instance_variable_get(:@reaper_thread))
        ensure
          transport.close
        end

        test "applies a finite session_idle_timeout by default and starts the reaper" do
          # Secure default: stateful mode expires idle sessions out of the box.
          transport = StreamableHTTPTransport.new(@server)
          assert_equal(
            StreamableHTTPTransport::DEFAULT_SESSION_IDLE_TIMEOUT,
            transport.instance_variable_get(:@session_idle_timeout),
          )
          assert(transport.instance_variable_get(:@reaper_thread).alive?)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          # A freshly created session is well within the timeout, so normal use is unaffected.
          session_id = transport.handle_request(init_request)[1]["mcp-session-id"]
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )

          assert_equal(200, transport.handle_request(request)[0])
        ensure
          transport.close
        end

        test "session_idle_timeout: nil opts out of expiry" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: nil)
          assert_nil(transport.instance_variable_get(:@session_idle_timeout))
          assert_nil(transport.instance_variable_get(:@reaper_thread))
        ensure
          transport.close
        end

        test "stateless mode keeps no idle timeout despite the secure default" do
          transport = StreamableHTTPTransport.new(@server, stateless: true)
          assert_nil(transport.instance_variable_get(:@session_idle_timeout))
          assert_nil(transport.instance_variable_get(:@reaper_thread))
        ensure
          transport.close
        end

        test "rejects new initialize with 503 once max_sessions is reached" do
          transport = StreamableHTTPTransport.new(@server, max_sessions: 2)

          2.times do
            request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json" },
              { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
            )
            assert_equal(200, transport.handle_request(request)[0])
          end

          overflow = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          response = transport.handle_request(overflow)

          assert_equal(503, response[0])
          assert_equal(2, transport.instance_variable_get(:@sessions).size)
        ensure
          transport.close
        end

        test "at the cap, reclaims an already-expired session before rejecting" do
          # A very short idle timeout so the first session is expired by the time the cap would otherwise reject
          # a new initialize; the expired slot is reclaimed.
          transport = StreamableHTTPTransport.new(@server, max_sessions: 1, session_idle_timeout: 0.01)
          init = lambda do
            transport.handle_request(create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json" },
              { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
            ))
          end

          assert_equal(200, init.call[0])
          sleep(0.05) # let the first session's idle timer expire
          second = init.call

          # The expired session was reclaimed in-line, so the second initialize succeeds (200) rather than
          # being rejected with 503, and the store stays at the cap.
          assert_equal(200, second[0])
          assert_equal(1, transport.instance_variable_get(:@sessions).size)
        ensure
          transport.close
        end

        test "max_sessions: nil opts out of the session cap" do
          transport = StreamableHTTPTransport.new(@server, max_sessions: nil)
          assert_nil(transport.instance_variable_get(:@max_sessions))
        ensure
          transport.close
        end

        test "raises ArgumentError for an invalid max_sessions" do
          [0, -1, 1.5, "10"].each do |invalid|
            assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, max_sessions: invalid) }
          end
        end

        [:session_idle_timeout, :listen_keepalive_interval, :server_to_client_request_timeout, :stream_write_timeout, :max_stream_lifetime].each do |option|
          test "#{option} requires a finite positive timeout" do
            [Float::INFINITY, Float::NAN, -Float::INFINITY, Complex(1, 2), false, "5"].each do |invalid|
              assert_raises(ArgumentError, "#{option}: #{invalid.inspect}") do
                StreamableHTTPTransport.new(@server, **{ option => invalid }).close
              end
            end
          end
        end

        test "an invalid session_idle_timeout is reported as such whatever the mode" do
          [true, false].each do |stateless|
            [false, Float::INFINITY, Float::NAN, 0, -1, "5"].each do |invalid|
              error = assert_raises(ArgumentError, "stateless: #{stateless}, #{invalid.inspect}") do
                StreamableHTTPTransport.new(@server, stateless: stateless, session_idle_timeout: invalid).close
              end

              assert_equal("session_idle_timeout must be a positive finite number, or nil to disable the timeout.", error.message)
            end

            StreamableHTTPTransport.new(@server, stateless: stateless, session_idle_timeout: nil).close
          end
        end

        test "raises ArgumentError when session_idle_timeout is zero" do
          error = assert_raises(ArgumentError) do
            StreamableHTTPTransport.new(@server, session_idle_timeout: 0)
          end
          assert_equal("session_idle_timeout must be a positive finite number, or nil to disable the timeout.", error.message)
        end

        test "raises ArgumentError when session_idle_timeout is negative" do
          error = assert_raises(ArgumentError) do
            StreamableHTTPTransport.new(@server, session_idle_timeout: -1)
          end
          assert_equal("session_idle_timeout must be a positive finite number, or nil to disable the timeout.", error.message)
        end

        test "raises ArgumentError when session_idle_timeout is used with stateless mode" do
          error = assert_raises(ArgumentError) do
            StreamableHTTPTransport.new(@server, stateless: true, session_idle_timeout: 3600)
          end
          assert_equal("session_idle_timeout is not supported in stateless mode.", error.message)
        end

        test "expired session does not receive targeted notification" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Wait for the session to exceed the idle timeout (0.01s)
          sleep(0.02)

          result = transport.send_notification("test/notify", { message: "hello" }, session_id: session_id)
          refute(result)
        ensure
          transport.close
        end

        test "expired session is skipped during broadcast notification" do
          transport = StreamableHTTPTransport.new(@server, session_idle_timeout: 0.01)

          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          # Attach a mock stream to the session
          stream = StringIO.new
          transport.instance_variable_get(:@sessions)[session_id][:get_sse_stream] = stream

          # Wait for the session to exceed the idle timeout (0.01s)
          sleep(0.02)

          sent_count = transport.send_notification("test/notify", { message: "hello" }, **{})
          assert_equal(0, sent_count)
        ensure
          transport.close
        end

        test "handles POST request with body including JSON-RPC response object and returns with no body" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
            },
            { jsonrpc: "2.0", result: "success", id: "123" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 202, response[0]
          assert_equal({}, response[1])
          assert_equal([], response[2])
        end

        test "POST response without session ID returns 400" do
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", result: "success", id: "123" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "Missing session ID", body["error"]["message"]
        end

        test "POST response with invalid session ID returns 404" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          @transport.handle_request(init_request)

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => "invalid-session-id",
            },
            { jsonrpc: "2.0", result: "success", id: "123" }.to_json,
          )

          response = @transport.handle_request(request)
          assert_equal 404, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "Session not found", body["error"]["message"]
        end

        test "handle_regular_request returns 404 for unknown session_id" do
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => "nonexistent-session",
            },
            { jsonrpc: "2.0", method: "ping", id: "456" }.to_json,
          )
          response = @transport.handle_request(request)
          assert_equal(404, response[0])
          body = JSON.parse(response[2][0])
          assert_equal("Session not found", body["error"]["message"])
        end

        test "session-scoped log notification is sent only to the originating session" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          server.logging_message_notification = MCP::LoggingMessageNotification.new(level: "debug")
          transport = StreamableHTTPTransport.new(server)

          server.define_tool(name: "log_tool") do |server_context:|
            server_context.notify_log_message(data: "secret", level: "info")
            Tool::Response.new([{ type: "text", text: "ok" }])
          end
          server.server_context = server

          # Create two sessions.
          init1 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "1",
              params: initialize_params(clientInfo: { name: "a", version: "1.0" }),
            }.to_json,
          )
          session1 = transport.handle_request(init1)[1]["mcp-session-id"]

          init2 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "2",
              params: initialize_params(clientInfo: { name: "b", version: "1.0" }),
            }.to_json,
          )
          session2 = transport.handle_request(init2)[1]["mcp-session-id"]

          # Connect SSE for both sessions.
          io1 = StringIO.new
          get1 = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session1 })
          response1 = transport.handle_request(get1)
          response1[2].call(io1) if response1[2].is_a?(Proc)

          io2 = StringIO.new
          get2 = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session2 })
          response2 = transport.handle_request(get2)
          response2[2].call(io2) if response2[2].is_a?(Proc)

          sleep(0.1)

          # Call tool from session 1.
          tool_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session1 },
            {
              jsonrpc: "2.0",
              method: "tools/call",
              id: "call-1",
              params: { name: "log_tool", arguments: {} },
            }.to_json,
          )
          tool_response = transport.handle_request(tool_request)
          post_io = StringIO.new
          tool_response[2].call(post_io)

          # Session 1's POST response stream should contain the log notification.
          assert_includes post_io.string, "secret"

          # GET SSE streams should NOT receive the log notification.
          io1.rewind
          refute_includes io1.read, "secret"
          io2.rewind
          refute_includes io2.read, "secret"
        end

        test "session-scoped progress notification is sent only to the originating session" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)

          server.define_tool(name: "progress_tool") do |server_context:|
            server_context.report_progress(50, total: 100, message: "halfway")
            Tool::Response.new([{ type: "text", text: "ok" }])
          end
          server.server_context = server

          # Create two sessions.
          init1 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "1",
              params: initialize_params(clientInfo: { name: "a", version: "1.0" }),
            }.to_json,
          )
          session1 = transport.handle_request(init1)[1]["mcp-session-id"]

          init2 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "2",
              params: initialize_params(clientInfo: { name: "b", version: "1.0" }),
            }.to_json,
          )
          session2 = transport.handle_request(init2)[1]["mcp-session-id"]

          # Connect SSE for both sessions.
          io1 = StringIO.new
          get1 = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session1 })
          response1 = transport.handle_request(get1)
          response1[2].call(io1) if response1[2].is_a?(Proc)

          io2 = StringIO.new
          get2 = create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session2 })
          response2 = transport.handle_request(get2)
          response2[2].call(io2) if response2[2].is_a?(Proc)

          sleep(0.1)

          # Call tool from session 1 with a progress token.
          tool_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session1 },
            {
              jsonrpc: "2.0",
              method: "tools/call",
              id: "call-1",
              params: {
                name: "progress_tool",
                arguments: {},
                _meta: { progressToken: "token-1" },
              },
            }.to_json,
          )
          tool_response = transport.handle_request(tool_request)
          post_io = StringIO.new
          tool_response[2].call(post_io)

          # Session 1's POST response stream should contain the progress notification.
          assert_includes post_io.string, "halfway"

          # GET SSE streams should NOT receive the progress notification.
          io1.rewind
          refute_includes io1.read, "halfway"
          io2.rewind
          refute_includes io2.read, "halfway"
        end

        test "each session stores its own client info independently" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)

          # Initialize session 1 with client "alpha".
          init1 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "1",
              params: initialize_params(clientInfo: { name: "alpha", version: "1.0" }),
            }.to_json,
          )
          session1 = transport.handle_request(init1)[1]["mcp-session-id"]

          # Initialize session 2 with client "beta".
          init2 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "2",
              params: initialize_params(clientInfo: { name: "beta", version: "2.0" }),
            }.to_json,
          )
          session2 = transport.handle_request(init2)[1]["mcp-session-id"]

          # Each session should have its own client info.
          sessions = transport.instance_variable_get(:@sessions)
          assert_equal({ name: "alpha", version: "1.0" }, sessions[session1][:server_session].client)
          assert_equal({ name: "beta", version: "2.0" }, sessions[session2][:server_session].client)
        end

        test "each session stores its own logging level independently" do
          server = Server.new(name: "test", tools: [], prompts: [], resources: [])
          transport = StreamableHTTPTransport.new(server)

          # Initialize two sessions.
          init1 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "1",
              params: initialize_params(clientInfo: { name: "a", version: "1.0" }),
            }.to_json,
          )
          session1 = transport.handle_request(init1)[1]["mcp-session-id"]

          init2 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            {
              jsonrpc: "2.0",
              method: "initialize",
              id: "2",
              params: initialize_params(clientInfo: { name: "b", version: "1.0" }),
            }.to_json,
          )
          session2 = transport.handle_request(init2)[1]["mcp-session-id"]

          # Session 1 sets log level to "error".
          set_level1 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session1 },
            {
              jsonrpc: "2.0",
              method: "logging/setLevel",
              id: "3",
              params: { level: "error" },
            }.to_json,
          )
          response1 = transport.handle_request(set_level1)
          response1[2].call(StringIO.new)

          # Session 2 sets log level to "debug".
          set_level2 = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session2 },
            {
              jsonrpc: "2.0",
              method: "logging/setLevel",
              id: "4",
              params: { level: "debug" },
            }.to_json,
          )
          response2 = transport.handle_request(set_level2)
          response2[2].call(StringIO.new)

          # Session 1 (error level) should not notify for "info", but should for "error".
          session1_logging = transport.instance_variable_get(:@sessions)[session1][:server_session].logging_message_notification
          refute session1_logging.should_notify?("info")
          assert session1_logging.should_notify?("error")

          # Session 2 (debug level) should notify for both "info" and "debug".
          session2_logging = transport.instance_variable_get(:@sessions)[session2][:server_session].logging_message_notification
          assert session2_logging.should_notify?("info")
          assert session2_logging.should_notify?("debug")
        end

        test "call(env) works as a Rack app for POST requests" do
          env = {
            "REQUEST_METHOD" => "POST",
            "PATH_INFO" => "/",
            "rack.input" => StringIO.new({ jsonrpc: "2.0", method: "initialize", id: "init-1", params: initialize_params }.to_json),
            "CONTENT_TYPE" => "application/json",
            "HTTP_ACCEPT" => "application/json, text/event-stream",
          }

          response = @transport.call(env)
          assert_equal 200, response[0]
          assert_equal "application/json", response[1]["content-type"]

          body = JSON.parse(response[2][0])
          assert_equal "2.0", body["jsonrpc"]
          assert_equal "init-1", body["id"]
        end

        test "call(env) returns 405 for unsupported HTTP methods" do
          env = {
            "REQUEST_METHOD" => "PUT",
            "PATH_INFO" => "/",
            "rack.input" => StringIO.new(""),
          }

          response = @transport.call(env)
          assert_equal 405, response[0]
        end

        test "call(env) handles GET SSE stream request" do
          init_env = {
            "REQUEST_METHOD" => "POST",
            "PATH_INFO" => "/",
            "rack.input" => StringIO.new({ jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json),
            "CONTENT_TYPE" => "application/json",
            "HTTP_ACCEPT" => "application/json, text/event-stream",
          }
          init_response = @transport.call(init_env)
          session_id = init_response[1]["mcp-session-id"]

          get_env = {
            "REQUEST_METHOD" => "GET",
            "PATH_INFO" => "/",
            "rack.input" => StringIO.new(""),
            "HTTP_ACCEPT" => "text/event-stream",
            "HTTP_MCP_SESSION_ID" => session_id,
          }

          response = @transport.call(get_env)
          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
          assert response[2].is_a?(Proc)
        end

        test "call(env) handles DELETE session request" do
          init_env = {
            "REQUEST_METHOD" => "POST",
            "PATH_INFO" => "/",
            "rack.input" => StringIO.new({ jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json),
            "CONTENT_TYPE" => "application/json",
            "HTTP_ACCEPT" => "application/json, text/event-stream",
          }
          init_response = @transport.call(init_env)
          session_id = init_response[1]["mcp-session-id"]

          delete_env = {
            "REQUEST_METHOD" => "DELETE",
            "PATH_INFO" => "/",
            "rack.input" => StringIO.new(""),
            "HTTP_MCP_SESSION_ID" => session_id,
          }

          response = @transport.call(delete_env)
          assert_equal 200, response[0]

          body = JSON.parse(response[2][0])
          assert body["success"]
        end

        test "SSE response headers are not frozen so Rack middleware can modify them" do
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init-frozen", params: initialize_params }.to_json,
          )
          init_response = @transport.handle_request(init_request)
          session_id = init_response[1]["mcp-session-id"]

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "tools/list", id: "sse-headers-1" }.to_json,
          )

          status, headers, = @transport.handle_request(request)
          assert_equal 200, status
          assert_equal "text/event-stream", headers["content-type"]
          refute headers.frozen?, "SSE response headers should not be frozen"
        end

        test "rejects a request body over max_request_bytes with 413 without reading it all" do
          transport = StreamableHTTPTransport.new(@server, max_request_bytes: 1024)
          oversized = { jsonrpc: "2.0", method: "initialize", id: "1", params: { x: "A" * 4096 } }.to_json

          # Content-Length present: rejected before reading.
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "CONTENT_LENGTH" => oversized.bytesize.to_s },
            oversized,
          )
          response = transport.handle_request(request)

          assert_equal 413, response[0]
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, JSON.parse(response[2][0]).dig("error", "code")
        end

        test "rejects an oversized body even when Content-Length is absent" do
          transport = StreamableHTTPTransport.new(@server, max_request_bytes: 1024)
          oversized = { jsonrpc: "2.0", method: "initialize", id: "1", params: { x: "A" * 4096 } }.to_json

          # No CONTENT_LENGTH: the bounded read must still catch it.
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            oversized,
          )
          response = transport.handle_request(request)

          assert_equal 413, response[0]
        end

        test "accepts a request body at the max_request_bytes boundary" do
          transport = StreamableHTTPTransport.new(@server, max_request_bytes: 4096)
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params }.to_json
          assert_operator body.bytesize, :<=, 4096

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            body,
          )
          response = transport.handle_request(request)

          assert_equal 200, response[0]
        end

        test "rejects an initialize body over max_initialize_request_bytes with 413 and creates no session" do
          transport = StreamableHTTPTransport.new(@server, max_initialize_request_bytes: 1024)
          params = initialize_params.merge(capabilities: { experimental: { padding: "A" * 2048 } })
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: params }.to_json

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 413, response[0]

          parsed = JSON.parse(response[2][0])

          assert_equal "1", parsed["id"]
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed.dig("error", "code")
          assert_includes parsed.dig("error", "message"), "initialize request body exceeds 1024 bytes"
          assert_nil response[1]["mcp-session-id"]
          assert_empty transport.instance_variable_get(:@sessions)
        ensure
          transport.close
        end

        test "accepts an initialize body exactly at max_initialize_request_bytes" do
          transport = StreamableHTTPTransport.new(@server, max_initialize_request_bytes: 4096)
          build = lambda do |padding|
            { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params.merge(capabilities: { experimental: { padding: padding } }) }.to_json
          end
          body = build.call("A" * (4096 - build.call("").bytesize))
          assert_equal 4096, body.bytesize

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 200, response[0]
          refute_nil response[1]["mcp-session-id"]

          # One byte more is over the bound.
          body = build.call("A" * (4097 - build.call("").bytesize))
          assert_equal 4097, body.bytesize

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 413, response[0]
          assert_equal 1, transport.instance_variable_get(:@sessions).size
        ensure
          transport.close
        end

        test "a regular request over max_initialize_request_bytes is bounded by max_request_bytes alone" do
          transport = StreamableHTTPTransport.new(@server, max_initialize_request_bytes: 1024)
          init_response = transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          ))
          session_id = init_response[1]["mcp-session-id"]
          body = { jsonrpc: "2.0", method: "ping", id: "2", params: { _meta: { padding: "A" * 4096 } } }.to_json

          response = transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            body,
          ))

          assert_equal 200, response[0]
        ensure
          transport.close
        end

        test "rejects an initialize whose params hold too many JSON values, even under the byte bound" do
          transport = StreamableHTTPTransport.new(@server)
          many = Array.new(StreamableHTTPTransport::MAX_INITIALIZE_PARAMS_VALUES) { {} }
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params(capabilities: { experimental: { many: many } }) }.to_json
          assert_operator body.bytesize, :<, StreamableHTTPTransport::DEFAULT_MAX_INITIALIZE_REQUEST_BYTES

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 413, response[0]
          parsed = JSON.parse(response[2][0])
          assert_equal "1", parsed["id"]
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed.dig("error", "code")
          assert_includes parsed.dig("error", "message"), "params exceed #{StreamableHTTPTransport::MAX_INITIALIZE_PARAMS_VALUES} JSON values"
          assert_empty transport.instance_variable_get(:@sessions)
        ensure
          transport.close
        end

        test "accepts an initialize whose params hold exactly MAX_INITIALIZE_PARAMS_VALUES JSON values" do
          limit = StreamableHTTPTransport::MAX_INITIALIZE_PARAMS_VALUES
          count_values = lambda do |value|
            case value
            when Hash then 1 + value.size + value.values.sum { |member| count_values.call(member) }
            when Array then 1 + value.sum { |member| count_values.call(member) }
            else 1
            end
          end

          # `JSON.parse` here yields String keys where the transport's parse yields Symbols; a key counts once either
          # way, so the fixed part is counted the same way the transport sees it.
          build = ->(size) { JSON.parse(initialize_params(capabilities: { experimental: { many: Array.new(size, 0) } }).to_json) }
          size = limit - count_values.call(build.call(0))
          params = build.call(size)
          assert_equal limit, count_values.call(params)

          transport = StreamableHTTPTransport.new(@server)
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: params }.to_json
          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))
          assert_equal 200, response[0]

          body = { jsonrpc: "2.0", method: "initialize", id: "2", params: build.call(size + 1) }.to_json
          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))
          assert_equal 413, response[0]
        ensure
          transport.close
        end

        test "the JSON value count includes object keys and stops on nested shapes" do
          transport = StreamableHTTPTransport.new(@server)

          # An object, its two keys, and their two scalar values: five values.
          refute transport.send(:json_values_exceed?, { "a" => 1, "b" => 2 }, 5)
          assert transport.send(:json_values_exceed?, { "a" => 1, "b" => 2 }, 4)

          # Many arrays each within the limit are refused together once their members would pass it.
          assert transport.send(:json_values_exceed?, Array.new(30) { Array.new(970, 0) }, 1_024)
        ensure
          transport.close
        end

        test "accepts an initialize whose params hold many JSON values within the bound" do
          transport = StreamableHTTPTransport.new(@server)
          body = {
            jsonrpc: "2.0",
            method: "initialize",
            id: "1",
            params: initialize_params(capabilities: { experimental: { many: Array.new(900) { {} } } }),
          }.to_json

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 200, response[0]
          refute_nil response[1]["mcp-session-id"]
        ensure
          transport.close
        end

        test "accepts a representative initialize with icons, every capability, and experimental members" do
          # A full `clientInfo` with several icons, every standard capability, an `experimental` object of many members,
          # and a `_meta` member together stay inside half of the value bound and a quarter of the byte bound.
          icons = Array.new(8) do |index|
            { src: "https://example.com/icon-#{index}.png", mimeType: "image/png", sizes: ["48x48", "96x96"], theme: "light" }
          end
          experimental = (0...30).to_h do |index|
            ["feature_#{index}", { enabled: true, level: index, tags: ["a", "b"] }]
          end
          params = initialize_params.merge(
            clientInfo: {
              name: "representative_client", version: "1.2.3", title: "Representative Client",
              websiteUrl: "https://example.com", icons: icons,
            },
            capabilities: {
              roots: { listChanged: true }, sampling: {}, elicitation: { form: {}, url: {} }, experimental: experimental,
            },
            _meta: { "example.com/trace": "abc123" },
          )
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: params }.to_json
          assert_operator body.bytesize, :<, StreamableHTTPTransport::DEFAULT_MAX_INITIALIZE_REQUEST_BYTES / 4
          transport = StreamableHTTPTransport.new(@server)
          limit = StreamableHTTPTransport::MAX_INITIALIZE_PARAMS_VALUES

          refute transport.send(:json_values_exceed?, JSON.parse(params.to_json), limit / 2)

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 200, response[0]
          refute_nil response[1]["mcp-session-id"]
        ensure
          transport.close
        end

        test "max_initialize_request_bytes: nil keeps the JSON value bound" do
          transport = StreamableHTTPTransport.new(@server, max_initialize_request_bytes: nil)
          many = Array.new(StreamableHTTPTransport::MAX_INITIALIZE_PARAMS_VALUES * 2) { {} }
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params(capabilities: { experimental: { many: many } }) }.to_json

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 413, response[0]
          assert_includes JSON.parse(response[2][0]).dig("error", "message"), "JSON values"
          assert_empty transport.instance_variable_get(:@sessions)
        ensure
          transport.close
        end

        test "stateless mode ignores the JSON value bound" do
          transport = StreamableHTTPTransport.new(@server, stateless: true)
          many = Array.new(StreamableHTTPTransport::MAX_INITIALIZE_PARAMS_VALUES * 2) { {} }
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: initialize_params(capabilities: { experimental: { many: many } }) }.to_json

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 200, response[0]
        ensure
          transport.close
        end

        test "max_initialize_request_bytes: nil removes the bound" do
          transport = StreamableHTTPTransport.new(@server, max_initialize_request_bytes: nil)
          params = initialize_params.merge(capabilities: { experimental: { padding: "A" * (128 * 1024) } })
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: params }.to_json

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 200, response[0]
          refute_nil response[1]["mcp-session-id"]
        ensure
          transport.close
        end

        test "stateless mode ignores max_initialize_request_bytes" do
          transport = StreamableHTTPTransport.new(@server, stateless: true, max_initialize_request_bytes: 1024)
          params = initialize_params.merge(capabilities: { experimental: { padding: "A" * 2048 } })
          body = { jsonrpc: "2.0", method: "initialize", id: "1", params: params }.to_json

          response = transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body))

          assert_equal 200, response[0]
        ensure
          transport.close
        end

        test "max_initialize_request_bytes rejects a non-positive value" do
          # The message is asserted: an unknown keyword raises `ArgumentError` too, so the class alone would not prove the keyword is validated.
          [0, "64"].each do |value|
            error = assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, max_initialize_request_bytes: value) }
            assert_equal "max_initialize_request_bytes must be a positive Integer or nil", error.message
          end
        end

        test "rejects deeply nested JSON beyond the nesting cap as a parse error" do
          depth = StreamableHTTPTransport::MAX_JSON_NESTING + 5
          nested = ("[" * depth) + ("]" * depth)
          body = %({"jsonrpc":"2.0","method":"initialize","id":"1","params":{"deep":#{nested}}})

          request = create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, body)
          response = @transport.handle_request(request)

          assert_equal 400, response[0]
          assert_equal JsonRpcHandler::ErrorCode::PARSE_ERROR, JSON.parse(response[2][0]).dig("error", "code")
        end

        test "raises ArgumentError for an invalid max_request_bytes" do
          [nil, 0, -1, 1.5, "1024"].each do |invalid|
            assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, max_request_bytes: invalid) }
          end
        end

        test "handle_request rejects headers carrying invalid UTF-8 bytes instead of raising" do
          # A Rack server hands headers over as ASCII-8BIT, but a test request or a framework can tag them UTF-8,
          # and String#downcase, #split, and regexps raise on invalid bytes in a UTF-8 string.
          invalid = ->(value) { "#{value}\xFF".dup.force_encoding(Encoding::UTF_8) }
          body = { jsonrpc: "2.0", method: "ping", id: "1" }.to_json
          expectations = [
            [{ "HTTP_HOST" => invalid.call("localhost") }, 403, "Forbidden: Invalid Host header"],
            [{ "HTTP_ORIGIN" => invalid.call("https://app.example.com") }, 403, "Forbidden: Invalid Origin header"],
            [{ "HTTP_ACCEPT" => invalid.call("application/json") }, 406, nil],
            [{ "CONTENT_TYPE" => invalid.call("application/json") }, 415, nil],
          ]

          expectations.each do |headers, expected_status, expected_message|
            request = create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }.merge(headers), body)

            status, _headers, response_body = @transport.handle_request(request)

            assert_equal expected_status, status, headers.keys.first
            assert_equal expected_message, JSON.parse(response_body.first)["error"]["message"] if expected_message
          end
        end

        test "GET request with an Accept header carrying invalid UTF-8 bytes returns 406 instead of raising" do
          # The GET path validates `Accept` outside any rescue, so the raise reached the web server before.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "123", params: initialize_params }.to_json,
          )
          session_id = @transport.handle_request(init_request)[1]["mcp-session-id"]

          request = create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_ACCEPT" => "text/event-stream\xFF".dup.force_encoding(Encoding::UTF_8),
            },
          )

          status, _headers, body = @transport.handle_request(request)

          assert_equal 406, status
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, JSON.parse(body.first)["error"]["code"]
        end

        test "handle_request returns 403 for POST when Origin is not in allowed_origins" do
          transport = StreamableHTTPTransport.new(@server, allowed_origins: ["https://app.example.com"])

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ORIGIN" => "https://evil.example.com",
            },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          )

          status, headers, body = transport.handle_request(request)
          assert_equal(403, status)
          assert_equal("application/json", headers["content-type"])
          parsed = JSON.parse(body.first)
          assert_equal(JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed["error"]["code"])
          assert_equal("Forbidden: Invalid Origin header", parsed["error"]["message"])
        ensure
          transport&.close
        end

        test "handle_request returns 403 for GET when Origin is not in allowed_origins" do
          transport = StreamableHTTPTransport.new(@server, allowed_origins: ["https://app.example.com"])

          request = create_rack_request(
            "GET",
            "/",
            { "HTTP_ORIGIN" => "https://evil.example.com" },
          )

          status, = transport.handle_request(request)
          assert_equal(403, status)
        ensure
          transport&.close
        end

        test "handle_request returns 403 for DELETE when Origin is not in allowed_origins" do
          transport = StreamableHTTPTransport.new(@server, allowed_origins: ["https://app.example.com"])

          request = create_rack_request(
            "DELETE",
            "/",
            {
              "HTTP_ORIGIN" => "https://evil.example.com",
              "HTTP_MCP_SESSION_ID" => "any",
            },
          )

          status, = transport.handle_request(request)
          assert_equal(403, status)
        ensure
          transport&.close
        end

        test "handle_request allows POST when Origin is in allowed_origins" do
          transport = StreamableHTTPTransport.new(@server, allowed_origins: ["https://app.example.com"])

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ORIGIN" => "https://app.example.com",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, = transport.handle_request(request)
          assert_equal(200, status)
        ensure
          transport&.close
        end

        test "handle_request allows POST when Origin header is absent (e.g. non-browser client)" do
          transport = StreamableHTTPTransport.new(@server, allowed_origins: ["https://app.example.com"])

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, = transport.handle_request(request)
          assert_equal(200, status)
        ensure
          transport&.close
        end

        test "handle_request rejects a cross-origin request by default (secure-by-default)" do
          # No allowed_origins configured: a browser cross-origin Origin is still rejected.
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_ORIGIN" => "https://anywhere.example.com",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, = @transport.handle_request(request)
          assert_equal 403, status
        end

        test "handle_request allows every Origin with allowed_origins: :any" do
          transport = StreamableHTTPTransport.new(@server, allowed_origins: :any)

          ["https://anywhere.example.com", "null", "chrome-extension://abcdefgh"].each do |origin|
            request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_ORIGIN" => origin },
              { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
            )

            status, = transport.handle_request(request)
            assert_equal(200, status, origin)
          end
        ensure
          transport&.close
        end

        test "rejects a Symbol other than :any for allowed_origins" do
          error = assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, allowed_origins: :all) }

          assert_equal(
            "allowed_origins must be an Array of Origin values or :any (got :all); " \
              ":any turns Origin validation off, for a server that requires a bearer token on every request",
            error.message,
          )
        end

        test "handle_request keeps the Host check with allowed_origins: :any" do
          transport = StreamableHTTPTransport.new(@server, allowed_origins: :any)

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_HOST" => "evil.example.com",
              "HTTP_ORIGIN" => "http://evil.example.com",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, _headers, body = transport.handle_request(request)
          assert_equal(403, status)
          assert_equal("Forbidden: Invalid Host header", JSON.parse(body.first)["error"]["message"])
        ensure
          transport&.close
        end

        test "handle_request allows a same-origin browser request" do
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_HOST" => "localhost:3000",
              "HTTP_ORIGIN" => "http://localhost:3000",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, = @transport.handle_request(request)
          assert_equal 200, status
        end

        test "handle_request rejects a rebound Host by default" do
          # DNS rebinding: a foreign Host re-pointed at the loopback server is rejected.
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_HOST" => "evil.example.com",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, headers, body = @transport.handle_request(request)
          assert_equal(403, status)
          assert_equal("application/json", headers["content-type"])
          parsed = JSON.parse(body.first)
          assert_equal(JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed["error"]["code"])
          assert_equal("Forbidden: Invalid Host header", parsed["error"]["message"])
        end

        test "handle_request allows loopback Host values by default" do
          ["127.0.0.1:8080", "localhost:3000", "[::1]:8080"].each do |host|
            transport = StreamableHTTPTransport.new(@server)
            request = create_rack_request(
              "POST",
              "/",
              {
                "CONTENT_TYPE" => "application/json",
                "HTTP_HOST" => host,
              },
              { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
            )

            status, = transport.handle_request(request)
            assert_equal(200, status, "expected #{host} to be allowed")
          ensure
            transport.close
          end
        end

        test "handle_request rejects a Host that is not exactly a host and an optional port" do
          [
            "localhost:80@evil.example.com",
            "localhost:8080, evil.example.com",
            "localhost:8080\nevil.example.com",
            "localhost:abc",
            "[::1].evil.example.com",
            "[localhost]:80",
            "[127.0.0.1]",
            "[::1]8080",
            "[::1",
            "",
          ].each do |host|
            transport = StreamableHTTPTransport.new(@server)
            request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_HOST" => host },
              { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
            )

            assert_equal(403, transport.handle_request(request).first, "expected #{host.inspect} to be rejected")
          ensure
            transport.close
          end
        end

        test "handle_request matches a bracketed IPv6 address with a zone in allowed_hosts" do
          transport = StreamableHTTPTransport.new(@server, allowed_hosts: ["fe80::1%25eth0"])
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_HOST" => "[fe80::1%25eth0]:8080" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          assert_equal(200, transport.handle_request(request).first)
        ensure
          transport.close
        end

        test "handle_request matches Host case-insensitively" do
          # Host names are case-insensitive, so an upper-cased loopback Host is allowed.
          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_HOST" => "LOCALHOST:3000",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, = @transport.handle_request(request)
          assert_equal(200, status)
        end

        test "handle_request allows a non-loopback Host listed in allowed_hosts" do
          transport = StreamableHTTPTransport.new(@server, allowed_hosts: ["app.example.com"])

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_HOST" => "app.example.com",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, = transport.handle_request(request)
          assert_equal(200, status)
        ensure
          transport.close
        end

        test "handle_request matches a host:port entry in allowed_hosts exactly" do
          transport = StreamableHTTPTransport.new(@server, allowed_hosts: ["app.example.com:8443"])

          allowed = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_HOST" => "app.example.com:8443" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          rejected = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_HOST" => "app.example.com:9000" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          assert_equal(200, transport.handle_request(allowed).first)
          assert_equal(403, transport.handle_request(rejected).first)
        ensure
          transport.close
        end

        test "handle_request treats a default port as same-origin" do
          # `Origin: http://localhost` (no port) is same-origin with `Host: localhost:80`.
          [
            ["http://localhost", "localhost:80"],
            ["https://localhost", "localhost:443"],
          ].each do |origin, host|
            transport = StreamableHTTPTransport.new(@server)
            request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_HOST" => host, "HTTP_ORIGIN" => origin },
              { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
            )

            assert_equal(200, transport.handle_request(request).first, "expected #{origin} / #{host} to match")
          ensure
            transport.close
          end
        end

        test "handle_request rejects opaque and malformed Origins" do
          ["null", "file:///etc/passwd", "http://localhost:3000/path", "localhost:3000", "//localhost:3000"].each do |origin|
            transport = StreamableHTTPTransport.new(@server)
            request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_HOST" => "localhost:3000", "HTTP_ORIGIN" => origin },
              { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
            )

            assert_equal(403, transport.handle_request(request).first, "expected #{origin} to be rejected")
          ensure
            transport.close
          end
        end

        test "handle_request enforces Host validation on GET requests" do
          request = create_rack_request(
            "GET",
            "/",
            { "HTTP_HOST" => "evil.example.com" },
          )

          status, = @transport.handle_request(request)
          assert_equal(403, status)
        end

        test "handle_request allows a request with no Host header" do
          # Non-browser clients may omit Host; the rebinding vector always carries one.
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, = @transport.handle_request(request)
          assert_equal(200, status)
        end

        test "handle_request skips DNS rebinding checks when protection is disabled" do
          transport = StreamableHTTPTransport.new(@server, dns_rebinding_protection: false)

          request = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_HOST" => "evil.example.com",
              "HTTP_ORIGIN" => "https://evil.example.com",
            },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )

          status, = transport.handle_request(request)
          assert_equal(200, status)
        ensure
          transport.close
        end

        test "rejects a POST to a session whose Origin differs from initialize with 403" do
          # Both origins are allow-listed so they pass DNS rebinding protection; the rejection
          # below comes from the per-session Origin-consistency gate, not from the rebinding check.
          transport = StreamableHTTPTransport.new(
            @server,
            enable_json_response: true,
            allowed_origins: ["https://app.example.com", "https://evil.example.com"],
          )
          init = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_ORIGIN" => "https://app.example.com" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init)[1]["mcp-session-id"]

          attacker = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_ORIGIN" => "https://evil.example.com",
            },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          )
          response = transport.handle_request(attacker)

          assert_equal(403, response[0])
        ensure
          transport.close
        end

        test "keeps a session bound to the Origin of its initialize with allowed_origins: :any" do
          transport = StreamableHTTPTransport.new(@server, enable_json_response: true, allowed_origins: :any)
          init = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_ORIGIN" => "https://app.example.com" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init)[1]["mcp-session-id"]

          statuses = ["https://app.example.com", "https://other.example.com"].map do |origin|
            request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id, "HTTP_ORIGIN" => origin },
              { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
            )
            transport.handle_request(request)[0]
          end

          assert_equal([200, 403], statuses)
        ensure
          transport.close
        end

        test "allows a POST with a matching Origin and one with no Origin" do
          transport = StreamableHTTPTransport.new(
            @server,
            enable_json_response: true,
            allowed_origins: ["https://app.example.com"],
          )
          init = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_ORIGIN" => "https://app.example.com" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init)[1]["mcp-session-id"]

          same_origin = create_rack_request(
            "POST",
            "/",
            {
              "CONTENT_TYPE" => "application/json",
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_ORIGIN" => "https://app.example.com",
            },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          )

          # A non-browser client that sends no Origin is not rejected by the built-in check.
          no_origin = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "ping", id: "2" }.to_json,
          )

          assert_equal(200, transport.handle_request(same_origin)[0])
          assert_equal(200, transport.handle_request(no_origin)[0])
        ensure
          transport.close
        end

        test "a custom session_request_validator rejects and allows requests" do
          allowed = { value: true }
          validator = ->(_request, _session_id) { allowed[:value] }
          transport = StreamableHTTPTransport.new(@server, enable_json_response: true, session_request_validator: validator)
          init = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init)[1]["mcp-session-id"]

          ping = lambda do
            create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
              { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
            )
          end

          assert_equal(200, transport.handle_request(ping.call)[0])
          allowed[:value] = false
          assert_equal(403, transport.handle_request(ping.call)[0])
        ensure
          transport.close
        end

        test "the validator also gates notification and response POSTs, not just regular requests" do
          # A stolen session ID must not be able to POST `notifications/cancelled` (which would cancel a victim's in-flight request)
          # or a client response by bypassing the ownership gate. `initialize` establishes the session and is exempt,
          # so a single transport whose validator always rejects still initializes.
          transport = StreamableHTTPTransport.new(
            @server,
            enable_json_response: true,
            session_request_validator: ->(_request, _session_id) { false },
          )
          init = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init)[1]["mcp-session-id"]
          refute_nil(session_id)

          headers = { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id }
          cancelled = create_rack_request(
            "POST",
            "/",
            headers,
            { jsonrpc: "2.0", method: "notifications/cancelled", params: { requestId: "1" } }.to_json,
          )
          client_response = create_rack_request(
            "POST",
            "/",
            headers,
            { jsonrpc: "2.0", id: "1", result: {} }.to_json,
          )

          assert_equal(403, transport.handle_request(cancelled)[0])
          assert_equal(403, transport.handle_request(client_response)[0])
        ensure
          transport.close
        end

        test "session_request_validator receives the request and session id" do
          seen = {}
          validator = ->(request, session_id) {
            seen[:origin] = request.env["HTTP_ORIGIN"]
            seen[:session_id] = session_id
            true
          }
          transport = StreamableHTTPTransport.new(
            @server,
            enable_json_response: true,
            allowed_origins: ["https://app.example.com"],
            session_request_validator: validator,
          )
          init = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init)[1]["mcp-session-id"]

          transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id, "HTTP_ORIGIN" => "https://app.example.com" },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          ))

          assert_equal(session_id, seen[:session_id])
          assert_equal("https://app.example.com", seen[:origin])
        ensure
          transport.close
        end

        test "session validation does not apply in stateless mode" do
          rejecting = ->(_request, _session_id) { false }
          transport = StreamableHTTPTransport.new(@server, stateless: true, enable_json_response: true, session_request_validator: rejecting)

          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "ping", id: "1" }.to_json,
          )
          response = transport.handle_request(request)

          # Stateless mode keeps no sessions, so the validator is never consulted.
          assert_equal(200, response[0])
        ensure
          transport.close
        end

        test "modern POST serves a single sessionless JSON exchange" do
          @server.define_tool(name: "echo_tool") do
            Tool::Response.new([{ type: "text", text: "ok" }])
          end

          response = @transport.handle_request(modern_rack_request(
            modern_body("tools/call", { name: "echo_tool", arguments: {} }),
            headers: { "HTTP_MCP_METHOD" => "tools/call", "HTTP_MCP_NAME" => "echo_tool" },
          ))

          assert_equal 200, response[0]
          refute response[1].key?("mcp-session-id")
          body = JSON.parse(response[2][0])
          assert_equal "ok", body.dig("result", "content", 0, "text")
        end

        test "modern POST answers a JSON key that is not valid UTF-8 with 400 and -32700" do
          # The era sniff parses a sessionless modern body before any rescue, so the `EncodingError` the parser
          # raises for such a key escaped the transport.
          body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"k\xFF\":1}".b

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 400, response[0]
          assert_equal JsonRpcHandler::ErrorCode::PARSE_ERROR, JSON.parse(response[2][0]).dig("error", "code")
        end

        test "modern POST with an unsupported header version returns 400 with -32022 and the supported list" do
          response = @transport.handle_request(modern_rack_request(
            modern_body("ping", {}, version: "2027-01-01"),
            version: "2027-01-01",
          ))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32022, body.dig("error", "code"))
          assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, body.dig("error", "data", "supported")
          assert_equal "2027-01-01", body.dig("error", "data", "requested")
        end

        test "modern POST answers 400 with -32022 when the requested version is not valid UTF-8" do
          # The echoed `requested` member is scrubbed, where `to_json` on the raw value raised and the rescue answered 500 with an exception report.
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, _context) { reported << error }
          version = "2026-07-28\xFF".dup.force_encoding(Encoding::UTF_8)

          response = @transport.handle_request(modern_rack_request(modern_body("ping", {}), version: version))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32022, body.dig("error", "code"))
          assert_equal "2026-07-28\uFFFD", body.dig("error", "data", "requested")
          assert_empty reported
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "modern POST answers 400 with -32020 when a mirror header that mismatches is not valid UTF-8" do
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, _context) { reported << error }
          invalid_method = "tools/call\xFF".dup.force_encoding(Encoding::UTF_8)
          invalid_name = "=?base64?#{["file:///\xFF".b].pack("m0")}?="

          by_method = @transport.handle_request(modern_rack_request(
            modern_body("ping", {}),
            headers: { "HTTP_MCP_METHOD" => invalid_method },
          ))
          by_name = @transport.handle_request(modern_rack_request(
            modern_body("resources/read", { uri: "file:///a.txt" }),
            headers: { "HTTP_MCP_NAME" => invalid_name },
          ))

          [by_method, by_name].each do |response|
            assert_equal 400, response[0]
            body = JSON.parse(response[2][0])
            assert_equal(-32020, body.dig("error", "code"))
            assert_includes body.dig("error", "message"), "\uFFFD"
          end
          assert_empty reported
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "modern POST answers 400 with -32020 when the body's envelope version is not valid UTF-8" do
          # The body side of the mismatch message comes out of the JSON parser, which passes such bytes through.
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, _context) { reported << error }
          body_string = modern_body("ping", {}, version: "2026-07-28X").b.sub("2026-07-28X", "2026-07-28\xFF".b)

          response = @transport.handle_request(modern_rack_request(body_string))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32020, body.dig("error", "code"))
          assert_includes body.dig("error", "message"), "\uFFFD"
          assert_empty reported
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "modern POST echoes a valid non-ASCII mirror header given as bytes in its -32020 message" do
          # A Rack server hands the header over as ASCII-8BIT; json 3.1 refuses to serialize such a string
          # when it holds bytes above 0x7F, valid UTF-8 or not, so the mismatch answered 500 there.
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, _context) { reported << error }

          response = @transport.handle_request(modern_rack_request(
            modern_body("ping", {}),
            headers: { "HTTP_MCP_METHOD" => "p\xC3\xAFng".b },
          ))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32020, body.dig("error", "code"))
          assert_includes body.dig("error", "message"), "p\u00EFng"
          assert_empty reported
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "modern POST with a header/body version mismatch returns 400 with -32020" do
          # Header names the supported modern version; the body envelope claims another.
          response = @transport.handle_request(modern_rack_request(
            modern_body("ping", {}, version: "2027-01-01"),
          ))

          assert_equal 400, response[0]
          assert_equal(-32020, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "modern POST with an Mcp-Method header mismatch returns 400 with -32020" do
          response = @transport.handle_request(modern_rack_request(
            modern_body("ping", {}),
            headers: { "HTTP_MCP_METHOD" => "tools/call" },
          ))

          assert_equal 400, response[0]
          assert_equal(-32020, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "modern POST answers a mismatching body value that is not a string without repeating it" do
          [5, [1], { a: 1 }, 10**20_000].each do |value|
            by_version = @transport.handle_request(modern_rack_request(modern_body("ping", {}, version: value)))
            by_method = @transport.handle_request(modern_rack_request(
              modern_body(value, {}),
              headers: { "HTTP_MCP_METHOD" => "ping" },
            ))
            by_name = @transport.handle_request(modern_rack_request(
              modern_body("tools/call", { name: value }),
              headers: { "HTTP_MCP_NAME" => "echo_tool" },
            ))

            {
              "MCP-Protocol-Version header value '2026-07-28'" => by_version,
              "Mcp-Method header value 'ping'" => by_method,
              "Mcp-Name header value 'echo_tool'" => by_name,
            }.each do |header, response|
              assert_equal 400, response[0]
              body = JSON.parse(response[2][0])
              assert_equal(-32020, body.dig("error", "code"))
              assert_equal(
                "Header mismatch: #{header} does not match the body value, which is not a string",
                body.dig("error", "message"),
              )
              refute body["error"].key?("data")
              refute_match(/\d{20}/, response[2][0])
            end
          end
        end

        test "modern POST refusals carry no id when the request id is not valid UTF-8" do
          # The refusal is built before the id is validated; one whose bytes could not be encoded made `to_json`
          # raise and the rescue answer 500 with an exception report.
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, _context) { reported << error }
          unsupported = modern_body("ping", {}, version: "2027-01-01").b.sub('"id":1', "\"id\":\"a\xFF\"".b)
          mismatched = modern_body("ping", {}).b.sub('"id":1', "\"id\":\"a\xFF\"".b)

          by_version = @transport.handle_request(modern_rack_request(unsupported, version: "2027-01-01"))
          by_header = @transport.handle_request(modern_rack_request(mismatched, headers: { "HTTP_MCP_METHOD" => "tools/call" }))

          [[by_version, -32022], [by_header, -32020]].each do |response, code|
            assert_equal 400, response[0]
            parsed = JSON.parse(response[2][0])
            assert_equal code, parsed.dig("error", "code")
            refute parsed.key?("id")
          end
          assert_empty reported
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "modern POST refusals keep an integer or string id and drop any other" do
          kept = ['""', "123456789012345678901234567890"]
          dropped = ["true", "1.5", "{}"]

          (kept + dropped).each do |id|
            body = modern_body("ping", {}, version: "2027-01-01").sub('"id":1', "\"id\":#{id}")

            response = @transport.handle_request(modern_rack_request(body, version: "2027-01-01"))

            assert_equal 400, response[0], id
            parsed = JSON.parse(response[2][0])
            assert_equal(-32022, parsed.dig("error", "code"), id)
            if kept.include?(id)
              assert_equal JSON.parse(id), parsed["id"], id
            else
              refute parsed.key?("id"), id
            end
          end
        end

        test "a POST whose integer id is beyond 128 bits is refused with no id on either lifecycle" do
          # Every refusal and response writes the id back, and writing a huge integer out is what costs the time,
          # so the refusal comes before anything echoes it and carries no id itself.
          @server.expects(:handle).never
          modern = modern_body("ping", {}).sub('"id":1', "\"id\":#{2**128}")
          legacy = { jsonrpc: "2.0", method: "initialize", id: 1, params: initialize_params }.to_json.sub('"id":1', "\"id\":#{2**128}")

          responses = [
            @transport.handle_request(modern_rack_request(modern)),
            @transport.handle_request(create_rack_request("POST", "/", { "CONTENT_TYPE" => "application/json" }, legacy)),
          ]

          responses.each do |response|
            assert_equal 400, response[0]
            parsed = JSON.parse(response[2][0])
            assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed.dig("error", "code")
            assert_equal "Invalid Request: id must be an integer of at most 128 bits", parsed.dig("error", "message")
            refute parsed.key?("id")
          end
        end

        test "modern POST without the Mcp-Method header returns 400 with -32020" do
          # The header is required on every modern POST; a missing required standard header is
          # a validation failure, matching the TypeScript SDK's enforcement.
          response = @transport.handle_request(modern_rack_request(
            modern_body("ping", {}),
            method_header: nil,
          ))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32020, body.dig("error", "code"))
          assert_includes body.dig("error", "message"), "Mcp-Method"
        end

        test "modern POST without the Mcp-Name header on a name-bearing method returns 400 with -32020" do
          response = @transport.handle_request(modern_rack_request(
            modern_body("tools/call", { name: "some_tool", arguments: {} }),
            name_header: nil,
          ))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32020, body.dig("error", "code"))
          assert_includes body.dig("error", "message"), "Mcp-Name"
        end

        test "modern POST decodes the base64 Mcp-Name sentinel and enforces the match" do
          # `Mcp-Name` mirrors `params.uri` for `resources/read`; a non-ASCII value arrives
          # wrapped in the `=?base64?...?=` sentinel produced by `MCP::Client::HTTP`.
          uri = "file:///日本語.txt"
          encoded = "=?base64?#{[uri].pack("m0")}?="

          matched = @transport.handle_request(modern_rack_request(
            modern_body("resources/read", { uri: uri }),
            headers: { "HTTP_MCP_NAME" => encoded },
          ))
          mismatched = @transport.handle_request(modern_rack_request(
            modern_body("resources/read", { uri: "file:///other.txt" }),
            headers: { "HTTP_MCP_NAME" => encoded },
          ))

          assert_equal 200, matched[0]
          assert_equal 400, mismatched[0]
          assert_equal(-32020, JSON.parse(mismatched[2][0]).dig("error", "code"))
        end

        test "modern POST checks Mcp-Name against the uri of a resources/read whatever name the params carry" do
          matched = @transport.handle_request(modern_rack_request(
            modern_body("resources/read", { uri: "file:///a.txt", name: "file:///b.txt" }),
            name_header: "file:///a.txt",
          ))
          mismatched = @transport.handle_request(modern_rack_request(
            modern_body("resources/read", { uri: "file:///a.txt", name: "file:///b.txt" }),
            name_header: "file:///b.txt",
          ))

          assert_equal 200, matched[0]
          assert_equal 400, mismatched[0]
          assert_equal(-32020, JSON.parse(mismatched[2][0]).dig("error", "code"))
        end

        test "modern POST rejects an Mcp-Session-Id header" do
          response = @transport.handle_request(modern_rack_request(
            modern_body("ping", {}),
            headers: { "HTTP_MCP_SESSION_ID" => "some-session" },
          ))

          assert_equal 400, response[0]
          assert_equal(-32600, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "modern GET and DELETE are not allowed" do
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_PROTOCOL_VERSION" => "2026-07-28" },
          )
          delete_request = create_rack_request(
            "DELETE",
            "/",
            { "HTTP_MCP_PROTOCOL_VERSION" => "2026-07-28" },
          )

          assert_equal 405, @transport.handle_request(get_request)[0]
          assert_equal 405, @transport.handle_request(delete_request)[0]
        end

        test "modern POST answers a reply that cannot be generated with Internal error" do
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(e, context) { reported << [e.class, context] }
          @server.define_tool(name: "invalid_text") do
            Tool::Response.new([{ type: "text", text: "\xFF".dup.force_encoding(Encoding::UTF_8) }])
          end

          response = @transport.handle_request(modern_rack_request(
            modern_body("tools/call", { name: "invalid_text", arguments: {} }),
          ))

          assert_equal 200, response[0]
          body = JSON.parse(response[2][0])
          assert_equal 1, body["id"]
          assert_equal({ "code" => -32603, "message" => "Internal error" }, body["error"])
          assert_equal([[JSON::GeneratorError, { error: "Failed to generate response" }]], reported)
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "modern POST maps an unknown method to 404 with -32601" do
          response = @transport.handle_request(modern_rack_request(modern_body("no/such_method", {})))

          assert_equal 404, response[0]
          assert_equal(-32601, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "modern POST maps a method of an undeclared capability to 404 with -32601" do
          server = Server.new(name: "tools_only", capabilities: { tools: {} })
          transport = StreamableHTTPTransport.new(server)

          response = transport.handle_request(modern_rack_request(modern_body("prompts/list", {})))

          assert_equal 404, response[0]

          body = JSON.parse(response[2][0])

          assert_equal(-32601, body.dig("error", "code"))
          assert_equal "Server does not support prompts (required for prompts/list)", body.dig("error", "data")
          assert_equal 1, body["id"]
        ensure
          transport.close
        end

        test "legacy POST answers a method of an undeclared capability with 200 and -32601" do
          server = Server.new(name: "tools_only", capabilities: { tools: {} })
          transport = StreamableHTTPTransport.new(server)
          init_response = transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          ))
          session_id = init_response[1]["mcp-session-id"]

          response = transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", method: "prompts/list", id: 1 }.to_json,
          ))

          assert_equal 200, response[0]

          io = StringIO.new
          response[2].call(io)
          body = JSON.parse(io.string.match(/^data: (.+)$/)[1])

          assert_equal(-32601, body.dig("error", "code"))
          assert_equal "Method not found", body.dig("error", "message")
          assert_equal "Server does not support prompts (required for prompts/list)", body.dig("error", "data")
          assert_equal 1, body["id"]
        ensure
          transport.close
        end

        test "modern POST requires the _meta envelope" do
          response = @transport.handle_request(modern_rack_request(
            { jsonrpc: "2.0", method: "tools/list", id: 1 }.to_json,
          ))

          assert_equal 400, response[0]
          assert_equal(-32602, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "modern POST rejects a _meta that is not an object with 400 and -32602" do
          ["not-an-object", []].each do |meta|
            response = @transport.handle_request(modern_rack_request(
              { jsonrpc: "2.0", method: "tools/list", id: 1, params: { _meta: meta } }.to_json,
            ))

            assert_equal 400, response[0]
            assert_equal(-32602, JSON.parse(response[2][0]).dig("error", "code"))
          end
        end

        test "legacy POST refuses a _meta that is not an object with -32602 before the tool runs" do
          calls = 0
          @server.define_tool(name: "meta_reader") do |server_context:|
            calls += 1
            server_context.dig(:_meta, :key)
            Tool::Response.new([])
          end
          session_id = initialize_test_session

          ["not-an-object", [], 42].each do |meta|
            response = @transport.handle_request(create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
              { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "meta_reader", arguments: {}, _meta: meta } }.to_json,
            ))
            body = if response[1]["content-type"].to_s.start_with?("text/event-stream")
              io = StringIO.new
              response[2].call(io)
              JSON.parse(io.string[/^data: (.+)$/, 1])
            else
              JSON.parse(response[2][0])
            end

            assert_equal 200, response[0]
            assert_equal(-32602, body.dig("error", "code"), meta.inspect)
            assert_equal "Invalid params: _meta must be an object", body.dig("error", "message")
          end
          assert_equal 0, calls
        end

        test "modern POST rejects an envelope missing clientCapabilities with 400 and -32602" do
          body = {
            jsonrpc: "2.0",
            method: "tools/list",
            id: 1,
            params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
          }.to_json

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 400, response[0]
          assert_equal(-32602, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "modern POST serves an envelope without the optional clientInfo" do
          body = {
            jsonrpc: "2.0",
            method: "tools/list",
            id: 1,
            params: {
              _meta: {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {},
              },
            },
          }.to_json

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 200, response[0]
          assert JSON.parse(response[2][0]).key?("result")
        end

        test "modern POST answers removed lifecycle methods with 404 and -32601" do
          MCP::Methods::MODERN_REMOVED_METHODS.each do |method|
            response = @transport.handle_request(modern_rack_request(modern_body(method, {})))

            assert_equal 404, response[0], "expected 404 for #{method}"
            body = JSON.parse(response[2][0])
            assert_equal(-32601, body.dig("error", "code"), "expected -32601 for #{method}")
            assert_equal 1, body["id"], "expected the request id to be preserved for #{method}"
          end
        end

        test "modern POST maps a missing client capability to 400 with -32021" do
          @server.define_tool(name: "guarded_tool") do |server_context:|
            server_context.require_client_capability!(:elicitation, :form)
            Tool::Response.new([{ type: "text", text: "ok" }])
          end

          response = @transport.handle_request(modern_rack_request(
            modern_body("tools/call", { name: "guarded_tool", arguments: {} }),
            headers: { "HTTP_MCP_NAME" => "guarded_tool" },
          ))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32021, body.dig("error", "code"))
          assert_equal({ "elicitation" => { "form" => {} } }, body.dig("error", "data", "requiredCapabilities"))
        end

        test "modern POST streams handler notifications ahead of the final response" do
          @server.define_tool(name: "progress_tool") do |server_context:|
            server_context.report_progress(50, total: 100)
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          body = {
            jsonrpc: "2.0",
            method: "tools/call",
            id: 1,
            params: {
              name: "progress_tool",
              arguments: {},
              _meta: {
                progressToken: "tok-1",
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": {},
              },
            },
          }.to_json

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
          frames = response[2][0].split("\n\n").reject(&:empty?).map do |chunk|
            JSON.parse(chunk.sub(/\Aevent: message\ndata: /, ""))
          end
          assert_equal "notifications/progress", frames.first["method"]
          assert_equal "tok-1", frames.first.dig("params", "progressToken")
          assert frames.last.key?("result"), "expected the final frame to carry the result"
          assert_equal 1, frames.last["id"]
        end

        test "modern POST leaves a resource update to the subscriptions/listen streams" do
          body = {
            jsonrpc: "2.0",
            method: "tools/call",
            id: 1,
            params: {
              name: "update",
              arguments: {},
              _meta: {
                progressToken: "tok-1",
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {},
              },
            },
          }.to_json

          [false, true].each do |stream_request_notifications|
            server = Server.new(name: "updates", capabilities: { tools: {}, resources: { subscribe: true } })
            server.define_tool(name: "update") do |server_context:|
              server_context.notify_resources_updated(uri: "file:///a.txt")
              server_context.report_progress(1)
              Tool::Response.new([{ type: "text", text: "updated" }])
            end
            transport = StreamableHTTPTransport.new(server, stream_request_notifications: stream_request_notifications)
            listen_io = open_listen_stream(
              id: "listen-1",
              notifications: { resourceSubscriptions: ["file:///a.txt"] },
              transport: transport,
            )

            response = transport.handle_request(modern_rack_request(body))
            io = StringIO.new
            stream_request_notifications ? response[2].call(io) : io.write(response[2][0])

            assert_equal ["notifications/progress", nil], sse_events(io).map { |event| event["method"] }
            assert_equal(
              ["notifications/subscriptions/acknowledged", "notifications/resources/updated"],
              sse_events(listen_io).map { |event| event["method"] },
            )
          ensure
            transport&.close
          end
        end

        test "modern POST bounds the buffered notifications per request" do
          # The sink holds notifications in memory until the handler returns, so a handler
          # emitting in proportion to client input must not grow one request without bound.
          overflow = 5
          delivery_results = []
          @server.define_tool(name: "flood_tool") do |server_context:|
            (StreamableHTTPTransport::MAX_MODERN_REQUEST_NOTIFICATIONS + overflow).times do |i|
              delivery_results << server_context.notify_log_message(data: "message #{i}", level: "info")
            end
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          body = {
            jsonrpc: "2.0",
            method: "tools/call",
            id: 1,
            params: {
              name: "flood_tool",
              arguments: {},
              _meta: {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": {},
                "io.modelcontextprotocol/logLevel": "info",
              },
            },
          }.to_json

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
          frames = response[2][0].split("\n\n").reject(&:empty?)
          assert_equal StreamableHTTPTransport::MAX_MODERN_REQUEST_NOTIFICATIONS + 1, frames.size
          assert_equal overflow, delivery_results.count { |result| result == false }
        end

        test "modern POST drops a handler notification that cannot be generated and keeps the response" do
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(e, context) { reported << [e.class, context[:error]] }
          delivery_results = []
          @server.define_tool(name: "logging_tool") do |server_context:|
            delivery_results << server_context.notify_log_message(data: "\xFF".dup.force_encoding(Encoding::UTF_8), level: "info")
            delivery_results << server_context.notify_log_message(data: "hi", level: "info")
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          body = {
            jsonrpc: "2.0",
            method: "tools/call",
            id: 1,
            params: {
              name: "logging_tool",
              arguments: {},
              _meta: {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": {},
                "io.modelcontextprotocol/logLevel": "info",
              },
            },
          }.to_json

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 200, response[0]
          frames = response[2][0].split("\n\n").reject(&:empty?).map do |chunk|
            JSON.parse(chunk.sub(/\Aevent: message\ndata: /, ""))
          end
          assert_equal 2, frames.size
          assert_equal "hi", frames.first.dig("params", "data")
          assert_equal [{ "type" => "text", "text" => "done" }], frames.last.dig("result", "content")
          assert_equal [false, true], delivery_results
          assert_equal [[JSON::GeneratorError, "Failed to generate notification"]], reported
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "modern POST without handler notifications keeps the single JSON exchange" do
          response = @transport.handle_request(modern_rack_request(modern_body("tools/list", {})))

          assert_equal 200, response[0]
          assert_equal "application/json", response[1]["content-type"]
        end

        test "modern POST suppresses log notifications without the envelope logLevel" do
          # SEP-2575: log delivery is authorized per request via the `_meta` logLevel;
          # the server-wide level does not apply to modern requests.
          @server.logging_message_notification = MCP::LoggingMessageNotification.new(level: "debug")
          @server.define_tool(name: "logging_tool") do |server_context:|
            server_context.notify_log_message(data: "hi", level: "info")
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          response = @transport.handle_request(modern_rack_request(
            modern_body("tools/call", { name: "logging_tool", arguments: {} }),
          ))

          assert_equal 200, response[0]
          assert_equal "application/json", response[1]["content-type"]
          refute_includes response[2][0], "notifications/message"
        end

        test "modern POST delivers log notifications when the envelope carries logLevel" do
          @server.define_tool(name: "logging_tool") do |server_context:|
            server_context.notify_log_message(data: "hi", level: "info")
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          body = {
            jsonrpc: "2.0",
            method: "tools/call",
            id: 1,
            params: {
              name: "logging_tool",
              arguments: {},
              _meta: {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": {},
                "io.modelcontextprotocol/logLevel": "info",
              },
            },
          }.to_json

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
          assert_includes response[2][0], "notifications/message"
        end

        test "modern POST treats an unrecognized envelope logLevel as absent" do
          # Matching the Python SDK, an unrecognized level reads as absent:
          # delivery stays off instead of erroring on every log call.
          reported = []
          configuration = MCP::Configuration.new(exception_reporter: ->(e, _ctx) { reported << e })
          server = Server.new(name: "log_level_test", configuration: configuration)
          transport = StreamableHTTPTransport.new(server, dns_rebinding_protection: false)
          server.define_tool(name: "logging_tool") do |server_context:|
            server_context.notify_log_message(data: "hi", level: "info")
            Tool::Response.new([{ type: "text", text: "done" }])
          end

          body = {
            jsonrpc: "2.0",
            method: "tools/call",
            id: 1,
            params: {
              name: "logging_tool",
              arguments: {},
              _meta: {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": {},
                "io.modelcontextprotocol/logLevel": "bogus",
              },
            },
          }.to_json

          response = transport.handle_request(modern_rack_request(body))

          assert_equal 200, response[0]
          assert_equal "application/json", response[1]["content-type"]
          refute_includes response[2][0], "notifications/message"
          assert_empty reported
        end

        test "modern POST serves server/discover carrying the envelope" do
          response = @transport.handle_request(modern_rack_request(modern_body("server/discover", {})))

          assert_equal 200, response[0]
          refute response[1].key?("mcp-session-id")
          body = JSON.parse(response[2][0])
          assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, body.dig("result", "supportedVersions")
        end

        test "modern POST rejects an envelope-less server/discover with 400 and -32602" do
          # The 2026-07-28 conformance requirements validate the `_meta` envelope on `server/discover` like
          # on every other modern request (SEP-2575).
          response = @transport.handle_request(modern_rack_request(
            { jsonrpc: "2.0", method: "server/discover", id: 1 }.to_json,
          ))

          assert_equal 400, response[0]
          assert_equal(-32602, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "legacy POST rejects a modern envelope body without the modern header as -32020" do
          # Without header-primary routing evidence, the body-level triple would silently fall through
          # the legacy path via the header default.
          session_id = initialize_test_session

          response = @transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            modern_body("ping", {}),
          ))

          assert_equal 400, response[0]
          assert_equal(-32020, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "POST initialize with the modern header is refused and starts no session" do
          # The header names the lifecycle that has no handshake.
          # Without `Mcp-Method`, the missing header is refused first.
          body = { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params(protocolVersion: "2025-11-25") }.to_json
          unmirrored = @transport.handle_request(modern_rack_request(body, method_header: nil))
          mirrored = @transport.handle_request(modern_rack_request(body))

          assert_equal(
            [[400, -32020], [404, -32601]],
            [unmirrored, mirrored].map { |response| [response[0], JSON.parse(response[2][0]).dig("error", "code")] },
          )
          [unmirrored, mirrored].each { |response| assert_empty(response[1].keys.grep(/session/i)) }
          assert_empty(@transport.instance_variable_get(:@sessions))
        end

        test "session-bound POST with the modern header is refused, whether or not it carries the modern envelope" do
          # Its mirrored headers would go uncompared on the legacy path, under a version whose intermediaries count on the comparison.
          called = []
          @server.define_tool(name: "echo") { |**| called << "echo" }
          @server.define_tool(name: "other") { |**| called << "other" }
          session_id = initialize_test_session
          legacy_call = { jsonrpc: "2.0", method: "tools/call", id: "call", params: { name: "other", arguments: {} } }.to_json

          [legacy_call, modern_body("tools/call", { name: "other", arguments: {} })].each do |body|
            ["echo", "other"].each do |name_header|
              response = @transport.handle_request(modern_rack_request(
                body,
                headers: { "HTTP_MCP_SESSION_ID" => session_id },
                name_header: name_header,
              ))

              assert_equal 400, response[0]
              assert_equal(-32600, JSON.parse(response[2][0]).dig("error", "code"))
            end
          end
          assert_empty(called)
        end

        test "a session goes on being served under its own version after a request with the modern header" do
          session_id = initialize_test_session
          list = { jsonrpc: "2.0", method: "tools/list", id: "list" }.to_json
          headers = { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id }

          refused = @transport.handle_request(create_rack_request("POST", "/", headers.merge("HTTP_MCP_PROTOCOL_VERSION" => "2026-07-28"), list))
          served = @transport.handle_request(create_rack_request("POST", "/", headers.merge("HTTP_MCP_PROTOCOL_VERSION" => "2025-11-25"), list))

          assert_equal 400, refused[0]
          assert_equal 200, served[0]
        end

        test "session-bound GET with the dual-era header opens the stream of the legacy session" do
          session_id = initialize_test_session

          response = @transport.handle_request(create_rack_request(
            "GET",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => "2026-07-28",
            },
          ))

          assert_equal 200, response[0]
          assert_equal "text/event-stream", response[1]["content-type"]
        end

        test "session-bound DELETE with the dual-era header terminates the legacy session" do
          session_id = initialize_test_session

          response = @transport.handle_request(create_rack_request(
            "DELETE",
            "/",
            {
              "HTTP_MCP_SESSION_ID" => session_id,
              "HTTP_MCP_PROTOCOL_VERSION" => "2026-07-28",
            },
          ))

          assert_equal 200, response[0]
        end

        test "a stateless transport serves a modern request that carries an Mcp-Session-Id, ignoring the header" do
          # No session exists in this mode, so the header names nothing, for example a stale id from a client
          # that talked to an older revision before.
          transport = StreamableHTTPTransport.new(@server, stateless: true)
          body = modern_body("tools/list", {})
          plain = transport.handle_request(modern_rack_request(body))

          response = transport.handle_request(modern_rack_request(body, headers: { "HTTP_MCP_SESSION_ID" => "stale-session" }))

          assert_equal 200, response[0]
          assert_equal plain[2], response[2]
          assert_equal "complete", JSON.parse(response[2][0]).dig("result", "resultType")
          assert_empty(response[1].keys.grep(/session/i))
        ensure
          transport.close
        end

        test "a stateless transport applies the modern checks to a request that carries an Mcp-Session-Id" do
          transport = StreamableHTTPTransport.new(@server, stateless: true)
          stale = { "HTTP_MCP_SESSION_ID" => "stale-session" }
          notification = {
            jsonrpc: "2.0",
            method: "notifications/cancelled",
            params: {
              requestId: 1,
              _meta: {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": {},
              },
            },
          }.to_json

          mismatched = transport.handle_request(modern_rack_request(modern_body("tools/list", {}), headers: stale, method_header: "prompts/list"))
          notified = transport.handle_request(modern_rack_request(notification, headers: stale))
          discovered = transport.handle_request(modern_rack_request(modern_body("server/discover", {}), headers: stale))

          assert_equal 400, mismatched[0]
          assert_equal(-32020, JSON.parse(mismatched[2][0]).dig("error", "code"))
          assert_equal 202, notified[0]
          assert_equal 200, discovered[0]
          assert_includes JSON.parse(discovered[2][0]).dig("result", "supportedVersions"), "2026-07-28"
          [mismatched, notified, discovered].each { |response| assert_empty(response[1].keys.grep(/session/i)) }
        ensure
          transport.close
        end

        test "a stateless transport compares the mirrored headers of a legacy body that carries an Mcp-Session-Id" do
          called = []
          @server.define_tool(name: "echo") { |**| called << "echo" }
          @server.define_tool(name: "other") { |**| called << "other" }
          transport = StreamableHTTPTransport.new(@server, stateless: true)
          stale = { "HTTP_MCP_SESSION_ID" => "stale-session" }
          legacy_call = { jsonrpc: "2.0", method: "tools/call", id: "call", params: { name: "other", arguments: {} } }.to_json
          initialize_body = { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params(protocolVersion: "2025-11-25") }.to_json

          misnamed = transport.handle_request(modern_rack_request(legacy_call, headers: stale, name_header: "echo"))
          mislabeled = transport.handle_request(modern_rack_request(legacy_call, headers: stale, method_header: "notifications/cancelled"))
          unenveloped = transport.handle_request(modern_rack_request(legacy_call, headers: stale))
          initialized = transport.handle_request(modern_rack_request(initialize_body, headers: stale))
          unparsable = transport.handle_request(modern_rack_request("{", headers: stale))

          assert_equal(
            [[400, -32020], [400, -32020], [400, -32602], [404, -32601], [400, -32700]],
            [misnamed, mislabeled, unenveloped, initialized, unparsable].map { |response| [response[0], JSON.parse(response[2][0]).dig("error", "code")] },
          )
          assert_empty(called)
        ensure
          transport.close
        end

        test "a stateless transport compares the Mcp-Param headers of a call that carries an Mcp-Session-Id, streamed or not" do
          called = []
          @server.define_tool(
            name: "regional",
            input_schema: { properties: { region: { type: "string", "x-mcp-header": "Region" } } },
          ) do |region:|
            called << region
          end

          enveloped = modern_body("tools/call", { name: "regional", arguments: { region: "us-west1" } })
          streamed = JSON.parse(enveloped).tap { |body| body["params"]["_meta"]["progressToken"] = "token" }.to_json

          [false, true].each do |stream_request_notifications|
            transport = StreamableHTTPTransport.new(@server, stateless: true, stream_request_notifications: stream_request_notifications)

            [enveloped, streamed].each do |body|
              response = transport.handle_request(modern_rack_request(
                body,
                headers: { "HTTP_MCP_SESSION_ID" => "stale-session", "HTTP_MCP_PARAM_REGION" => "us-east1" },
              ))

              assert_equal 400, response[0]
              assert_equal(-32020, JSON.parse(response[2][0]).dig("error", "code"))
            end
          ensure
            transport.close
          end
          assert_empty(called)
        end

        test "a stateless transport bounds the body of a modern request that carries an Mcp-Session-Id" do
          transport = StreamableHTTPTransport.new(@server, stateless: true, max_request_bytes: 64)

          response = transport.handle_request(modern_rack_request(
            modern_body("ping", { filler: "A" * 200 }),
            headers: { "HTTP_MCP_SESSION_ID" => "stale-session" },
          ))

          assert_equal(413, response[0])
        ensure
          transport.close
        end

        test "modern POST larger than max_request_bytes returns 413" do
          transport = StreamableHTTPTransport.new(@server, max_request_bytes: 64)
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_PROTOCOL_VERSION" => "2026-07-28" },
            modern_body("ping", { filler: "A" * 200 }),
          )

          response = transport.handle_request(request)
          assert_equal(413, response[0])
        ensure
          transport.close
        end

        test "subscriptions/listen opens an SSE stream and acknowledges the honored subset first" do
          # `resourceSubscriptions` honoring requires the `resources.subscribe` capability flag,
          # which the server defaults do not declare.
          server = Server.new(
            name: "listen_test",
            capabilities: { tools: { listChanged: true }, resources: { listChanged: true, subscribe: true } },
          )
          transport = StreamableHTTPTransport.new(server)

          io = open_listen_stream(
            id: "listen-1",
            notifications: { toolsListChanged: true, resourceSubscriptions: ["file:///a.txt"] },
            transport: transport,
          )

          events = sse_events(io)
          assert_equal(1, events.size)
          ack = events[0]
          assert_equal("notifications/subscriptions/acknowledged", ack["method"])
          assert_equal(
            { "toolsListChanged" => true, "resourceSubscriptions" => ["file:///a.txt"] },
            ack.dig("params", "notifications"),
          )
          assert_equal("listen-1", ack.dig("params", "_meta", "io.modelcontextprotocol/subscriptionId"))
        ensure
          transport.close
        end

        test "SSE responses disable proxy buffering" do
          # The spec asks servers to send `X-Accel-Buffering: no` on SSE streams so a reverse proxy
          # delivers events as they are written; on a listen stream, buffering would also swallow
          # the keepalive frames that detect a dropped peer.
          listen = @transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { toolsListChanged: true } }),
          ))

          session_id = initialize_test_session
          get_stream = @transport.handle_request(create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id }))

          assert_equal("no", listen[1]["x-accel-buffering"])
          assert_equal("no", get_stream[1]["x-accel-buffering"])
        end

        test "Rack::Deflater leaves the SSE responses to a client that accepts gzip as they are" do
          app = Rack::Deflater.new(@transport)
          session_id = initialize_test_session
          gzip = { "HTTP_ACCEPT_ENCODING" => "gzip" }
          legacy = gzip.merge("CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id)
          listen = modern_rack_request(modern_listen_body(id: "listen-1", params: { notifications: { toolsListChanged: true } }))

          {
            "\"id\":\"ping-1\",\"result\":{}" => create_rack_request("POST", "/", legacy, { jsonrpc: "2.0", id: "ping-1", method: "ping" }.to_json).env,
            "notifications/tools/list_changed" => create_rack_request("GET", "/", legacy).env,
            "notifications/subscriptions/acknowledged" => listen.env.merge(gzip),
          }.each do |expected, env|
            status, headers, body = app.call(env)
            stream = TestStream.new
            body.call(stream)
            @server.notify_tools_list_changed

            assert_equal(200, status)
            assert_equal("text/event-stream", headers["content-type"])
            refute(headers.key?("content-encoding"))
            assert_includes(stream.string, expected)
          end
        end

        test "subscriptions/listen acknowledgement omits notification types the server does not support" do
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server)

          io = open_listen_stream(
            id: "listen-1",
            notifications: { toolsListChanged: true, promptsListChanged: true, resourceSubscriptions: ["file:///a.txt"] },
            transport: transport,
          )

          ack = sse_events(io)[0]
          assert_equal({ "toolsListChanged" => true }, ack.dig("params", "notifications"))
        ensure
          transport.close
        end

        test "subscriptions/listen requires a notifications filter object" do
          response = @transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: {}),
          ))

          assert_equal 400, response[0]
          assert_equal(-32602, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "subscriptions/listen requires resourceSubscriptions to be an array of strings" do
          # The specification types the member as an optional `string[]`. The TypeScript SDK refuses anything else, `null` included,
          # at schema validation, and the Python SDK refuses a non-string element there too (it reads `null` as absent);
          # either way the refusal comes before any capability is consulted, so it does not depend on `subscribe` being declared.
          ["file:///a.txt", ["file:///a.txt", 1], [nil], nil].each do |resource_subscriptions|
            response = @transport.handle_request(modern_rack_request(
              modern_listen_body(id: "listen-1", params: { notifications: { resourceSubscriptions: resource_subscriptions } }),
            ))

            assert_equal 400, response[0]
            body = JSON.parse(response[2][0])
            assert_equal(-32602, body.dig("error", "code"))
            assert_includes body.dig("error", "message"), "array of strings"
            assert_empty @transport.instance_variable_get(:@listen_subscriptions)
          end
        end

        test "subscriptions/listen refuses resourceSubscriptions over max_resource_subscription_bytes" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })
          transport = StreamableHTTPTransport.new(server, max_resource_subscription_bytes: 26)

          # Two 13-byte URIs fit exactly; one byte more does not.
          within = ["file:///a.txt", "file:///b.txt"]
          over = within + ["x"]

          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { resourceSubscriptions: over } }),
          ))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal "listen-1", body["id"]
          assert_equal(-32602, body.dig("error", "code"))
          assert_includes body.dig("error", "message"), "26 bytes"
          assert_empty transport.instance_variable_get(:@listen_subscriptions)

          io = open_listen_stream(id: "listen-2", notifications: { resourceSubscriptions: within }, transport: transport)

          assert_equal within, sse_events(io).first.dig("params", "notifications", "resourceSubscriptions")
        ensure
          transport.close
        end

        test "subscriptions/listen counts each resource URI once and stores the URIs as a set" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })

          # The bound admits one 13-byte URI, so the request passes only because its duplicate is dropped first.
          transport = StreamableHTTPTransport.new(server, max_resource_subscription_bytes: 13)

          io = open_listen_stream(
            id: "listen-1",
            notifications: { resourceSubscriptions: ["file:///a.txt", "file:///a.txt"] },
            transport: transport,
          )

          assert_equal ["file:///a.txt"], sse_events(io).first.dig("params", "notifications", "resourceSubscriptions")
          entry = transport.instance_variable_get(:@listen_subscriptions).values.first
          assert_equal Set.new(["file:///a.txt"]), entry[:resource_uris]
          refute entry[:filter].key?(:resourceSubscriptions), "the entry keeps the URIs only as the Set"

          transport.send_notification("notifications/resources/updated", { uri: "file:///a.txt" }, **{})

          assert_equal 2, sse_events(io).size
        ensure
          transport.close
        end

        test "max_resource_subscription_bytes: nil removes the bound" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })
          transport = StreamableHTTPTransport.new(server, max_resource_subscription_bytes: nil)

          # About 100 KiB of URIs, over the default byte bound but within the URI count bound.
          uris = Array.new(1_000) { |index| "file:///resource/#{index.to_s.rjust(80, "0")}.txt" }

          io = open_listen_stream(id: "listen-1", notifications: { resourceSubscriptions: uris }, transport: transport)

          assert_equal uris, sse_events(io).first.dig("params", "notifications", "resourceSubscriptions")
        ensure
          transport.close
        end

        test "subscriptions/listen refuses more distinct resource URIs than MAX_RESOURCE_SUBSCRIPTION_URIS" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })

          # The count bound applies even with the byte bound removed.
          transport = StreamableHTTPTransport.new(server, max_resource_subscription_bytes: nil)
          limit = StreamableHTTPTransport::MAX_RESOURCE_SUBSCRIPTION_URIS
          uris = Array.new(limit + 1) { |index| "u#{index}" }

          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { resourceSubscriptions: uris } }),
          ))

          assert_equal 400, response[0]
          body = JSON.parse(response[2][0])
          assert_equal(-32602, body.dig("error", "code"))
          assert_includes body.dig("error", "message"), "#{limit} URIs"
          assert_empty transport.instance_variable_get(:@listen_subscriptions)

          # Exactly at the bound, with the extra URI a duplicate, is accepted.
          io = open_listen_stream(
            id: "listen-2",
            notifications: { resourceSubscriptions: uris.first(limit) + [uris.first] },
            transport: transport,
          )

          assert_equal limit, sse_events(io).first.dig("params", "notifications", "resourceSubscriptions").size
        ensure
          transport.close
        end

        test "subscriptions/listen applies the URI count bound under the default byte bound" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })
          transport = StreamableHTTPTransport.new(server)
          limit = StreamableHTTPTransport::MAX_RESOURCE_SUBSCRIPTION_URIS

          # Short URIs: over the count bound while far inside the default 64 KiB byte bound.
          uris = Array.new(limit + 1) { |index| "u#{index}" }

          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { resourceSubscriptions: uris } }),
          ))

          assert_equal 400, response[0]
          assert_includes JSON.parse(response[2][0]).dig("error", "message"), "#{limit} URIs"
          assert_empty transport.instance_variable_get(:@listen_subscriptions)
        ensure
          transport.close
        end

        test "subscriptions/listen measures resource URIs in bytes, not characters" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })

          # 13 characters but 14 bytes: a bound of the character count refuses the URI, one of the byte count admits it.
          uri = "file:///#{0xE9.chr(Encoding::UTF_8)}.txt"
          transport = StreamableHTTPTransport.new(server, max_resource_subscription_bytes: uri.length)

          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { resourceSubscriptions: [uri] } }),
          ))

          assert_equal 400, response[0]
          assert_includes JSON.parse(response[2][0]).dig("error", "message"), "#{uri.length} bytes"

          accepting = StreamableHTTPTransport.new(server, max_resource_subscription_bytes: uri.bytesize)
          io = open_listen_stream(id: "listen-2", notifications: { resourceSubscriptions: [uri] }, transport: accepting)

          assert_equal [uri], sse_events(io).first.dig("params", "notifications", "resourceSubscriptions")
        ensure
          transport.close
          accepting.close
        end

        test "subscriptions/listen applies the resource URI bounds without the subscribe capability" do
          # The bounds limit the request itself, so a server that honors no resource subscriptions refuses
          # an over-bound request too rather than acknowledging it with the URIs dropped.
          transport = StreamableHTTPTransport.new(@server, max_resource_subscription_bytes: 16)

          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { resourceSubscriptions: ["file:///long-enough.txt"] } }),
          ))

          assert_equal 400, response[0]
          assert_includes JSON.parse(response[2][0]).dig("error", "message"), "16 bytes"
        ensure
          transport.close
        end

        test "max_resource_subscription_bytes rejects a non-positive value" do
          # The message is asserted: an unknown keyword raises `ArgumentError` too, so the class alone would not prove the keyword is validated.
          [0, "64"].each do |value|
            error = assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, max_resource_subscription_bytes: value) }
            assert_equal "max_resource_subscription_bytes must be a positive Integer or nil", error.message
          end
        end

        test "subscriptions/listen requires the modern _meta envelope" do
          response = @transport.handle_request(modern_rack_request(
            { jsonrpc: "2.0", method: "subscriptions/listen", id: "listen-1", params: { notifications: {} } }.to_json,
          ))

          assert_equal 400, response[0]
          assert_equal(-32600, JSON.parse(response[2][0]).dig("error", "code"))
        end

        test "subscriptions/listen delivers only opted-in notifications with the subscriptionId" do
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })

          @server.notify_tools_list_changed
          # Not opted in: MUST NOT be delivered.
          @server.notify_prompts_list_changed

          events = sse_events(io)
          assert_equal 2, events.size
          assert_equal "notifications/subscriptions/acknowledged", events[0]["method"]
          assert_equal "notifications/tools/list_changed", events[1]["method"]
          assert_equal "listen-1", events[1].dig("params", "_meta", "io.modelcontextprotocol/subscriptionId")
        end

        test "subscriptions/listen delivers resource updates only for subscribed URIs" do
          server = Server.new(
            name: "listen_test",
            capabilities: { resources: { listChanged: true, subscribe: true } },
          )
          transport = StreamableHTTPTransport.new(server)

          io = open_listen_stream(
            id: "listen-1",
            notifications: { resourceSubscriptions: ["file:///subscribed.txt"] },
            transport: transport,
          )

          # `**{}` keeps the params Hash positional on Ruby 2.7, matching the other `send_notification` tests.
          transport.send_notification("notifications/resources/updated", { uri: "file:///subscribed.txt" }, **{})
          transport.send_notification("notifications/resources/updated", { uri: "file:///other.txt" }, **{})

          events = sse_events(io)
          assert_equal(2, events.size)
          assert_equal("notifications/resources/updated", events[1]["method"])
          assert_equal("file:///subscribed.txt", events[1].dig("params", "uri"))
          assert_equal("listen-1", events[1].dig("params", "_meta", "io.modelcontextprotocol/subscriptionId"))
        ensure
          transport.close
        end

        test "subscriptions/listen honors only the resource URIs the resources_subscribe_handler accepts" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })
          requested = []
          server.resources_subscribe_handler do |params|
            requested << params[:uri]
            raise RequestHandlerError.new("Forbidden", params, error_type: :invalid_params) if params[:uri] == "file:///private.txt"
          end
          transport = StreamableHTTPTransport.new(server)

          io = open_listen_stream(
            id: "listen-1",
            notifications: { resourceSubscriptions: ["file:///public.txt", "file:///private.txt", "file:///public.txt"] },
            transport: transport,
          )

          assert_equal ["file:///public.txt", "file:///private.txt"], requested
          assert_equal ["file:///public.txt"], sse_events(io).first.dig("params", "notifications", "resourceSubscriptions")

          transport.send_notification("notifications/resources/updated", { uri: "file:///private.txt" }, **{})
          transport.send_notification("notifications/resources/updated", { uri: "file:///public.txt" }, **{})

          assert_equal ["file:///public.txt"], sse_events(io).drop(1).map { |event| event.dig("params", "uri") }
        ensure
          transport.close
        end

        test "subscriptions/listen passes its _meta to the resources_subscribe_handler" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })
          seen = []
          server.resources_subscribe_handler do |params, server_context:|
            seen << [params.dig(:_meta, :"io.modelcontextprotocol/clientInfo", :name), server_context[:_meta].equal?(params[:_meta])]
          end
          transport = StreamableHTTPTransport.new(server)

          io = open_listen_stream(id: "listen-1", notifications: { resourceSubscriptions: ["file:///a.txt"] }, transport: transport)

          assert_equal [["modern_client", true]], seen
          assert_equal ["file:///a.txt"], sse_events(io).first.dig("params", "notifications", "resourceSubscriptions")
        ensure
          transport.close
        end

        test "subscriptions/listen does not call the resources_subscribe_handler without the subscribe capability" do
          server = Server.new(name: "listen_test", capabilities: { resources: { listChanged: true } })
          server.resources_subscribe_handler { |_params| flunk "the handler must not be called" }
          transport = StreamableHTTPTransport.new(server)

          io = open_listen_stream(
            id: "listen-1",
            notifications: { resourcesListChanged: true, resourceSubscriptions: ["file:///a.txt"] },
            transport: transport,
          )

          assert_equal({ "resourcesListChanged" => true }, sse_events(io).first.dig("params", "notifications"))
        ensure
          transport.close
        end

        test "subscriptions/listen omits resourceSubscriptions when the resources_subscribe_handler accepts none" do
          server = Server.new(
            name: "listen_test",
            capabilities: { resources: { listChanged: true, subscribe: true } },
          )
          server.resources_subscribe_handler { |_params| raise "denied" }
          transport = StreamableHTTPTransport.new(server)

          io = open_listen_stream(
            id: "listen-1",
            notifications: { resourcesListChanged: true, resourceSubscriptions: ["file:///private.txt"] },
            transport: transport,
          )

          assert_equal({ "resourcesListChanged" => true }, sse_events(io).first.dig("params", "notifications"))
          assert_empty transport.instance_variable_get(:@listen_subscriptions).values.first[:resource_uris]
        ensure
          transport.close
        end

        test "notifications are delivered only after the listen acknowledgement" do
          # Inject an entry in the registered-but-not-yet-acknowledged state: the window between
          # the registry insert and the acknowledgement write, which happens outside the lock.
          io = StringIO.new
          @transport.instance_variable_get(:@listen_subscriptions)["listen-1"] = {
            request_id: "listen-1",
            stream: io,
            filter: { toolsListChanged: true },
            resource_uris: Set.new,
            active: false,
            write_mutex: Mutex.new,
            keepalive_wakeup: ConditionVariable.new,
          }

          @server.notify_tools_list_changed

          assert_empty sse_events(io)

          @transport.instance_variable_get(:@listen_subscriptions)["listen-1"][:active] = true
          @server.notify_tools_list_changed

          assert_equal ["notifications/tools/list_changed"], sse_events(io).map { |event| event["method"] }
        end

        test "a delivery racing the graceful teardown cannot write after the final result" do
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          registry = @transport.instance_variable_get(:@listen_subscriptions)
          subscription_key, entry = registry.first

          @transport.close

          # Simulate an in-flight delivery that snapshotted the entry before teardown cleared
          # the registry: the closed flag set under the write mutex makes it a no-op.
          registry[subscription_key] = entry
          @server.notify_tools_list_changed

          events = sse_events(io)

          assert_equal "complete", events.last.dig("result", "resultType")
          refute(events.any? { |event| event["method"] == "notifications/tools/list_changed" })
        end

        test "subscriptions/listen refuses an id that is not valid UTF-8 without registering a stream" do
          body = modern_listen_body(id: "listen-BAD", params: { notifications: { toolsListChanged: true } }).b.sub("BAD", "\xFF".b)

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 400, response[0]

          parsed = JSON.parse(response[2][0])

          # No id member: the MCP schema allows only a string or an integer there, so an id that cannot be
          # read is left out, where JSON-RPC 2.0 would put a null.
          refute parsed.key?("id")
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed.dig("error", "code")
          assert_empty @transport.instance_variable_get(:@listen_subscriptions)
        end

        test "subscriptions/listen refuses a request that is not JSON-RPC 2.0 without registering a stream" do
          [{ jsonrpc: "1.0" }, { jsonrpc: 2 }, {}].each do |version|
            body = JSON.parse(modern_listen_body(id: "listen-1", params: { notifications: { toolsListChanged: true } }))
            body.delete("jsonrpc")

            response = @transport.handle_request(modern_rack_request(body.merge(version).to_json))

            assert_equal 400, response[0], "jsonrpc #{version.inspect}"
            parsed = JSON.parse(response[2][0])
            assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed.dig("error", "code")
            assert_equal "listen-1", parsed["id"]
            assert_empty @transport.instance_variable_get(:@listen_subscriptions)
          end
        end

        test "subscriptions/listen refuses an id that is neither a string nor an integer without registering a stream" do
          [nil, false, true, 1.5, [1], { "a" => 1 }].each do |id|
            response = @transport.handle_request(modern_rack_request(
              modern_listen_body(id: id, params: { notifications: { toolsListChanged: true } }),
            ))

            assert_equal 400, response[0], "id #{id.inspect}"
            parsed = JSON.parse(response[2][0])
            refute parsed.key?("id")
            assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, parsed.dig("error", "code")
            assert_empty @transport.instance_variable_get(:@listen_subscriptions)
          end

          open_listen_stream(id: 0, notifications: { toolsListChanged: true })
        end

        test "subscriptions/listen refuses a resource URI that is not valid UTF-8 without registering a stream" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })
          transport = StreamableHTTPTransport.new(server, listen_keepalive_interval: nil)
          body = modern_listen_body(
            id: "listen-1",
            params: { notifications: { resourceSubscriptions: ["file:///BAD"] } }
          ).b.sub("BAD", "\xFF".b)

          response = transport.handle_request(modern_rack_request(body))

          assert_equal 400, response[0]

          parsed = JSON.parse(response[2][0])

          assert_equal "listen-1", parsed["id"]
          assert_equal(-32602, parsed.dig("error", "code"))
          assert_empty transport.instance_variable_get(:@listen_subscriptions)
        ensure
          transport.close
        end

        test "subscriptions/listen acknowledges without a resource URI that is not valid UTF-8 when subscribe is not declared" do
          # Without the `subscribe` capability the URIs are not honored, so the acknowledgement never echoes
          # the unencodable one and the request is served.
          body = modern_listen_body(
            id: "listen-1",
            params: { notifications: { toolsListChanged: true, resourceSubscriptions: ["file:///BAD"] } },
          ).b.sub("BAD", "\xFF".b)

          response = @transport.handle_request(modern_rack_request(body))

          assert_equal 200, response[0]

          io = StringIO.new
          response[2].call(io)
          acknowledgement = sse_events(io).first

          assert_equal "notifications/subscriptions/acknowledged", acknowledgement["method"]
          refute acknowledgement.dig("params", "notifications").key?("resourceSubscriptions")
        end

        test "subscriptions/listen refuses a request past the stream cap before checking its resource URIs" do
          server = Server.new(name: "listen_test", capabilities: { resources: { subscribe: true } })
          transport = StreamableHTTPTransport.new(server, max_listen_subscriptions: 1, listen_keepalive_interval: nil)
          open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)
          body = modern_listen_body(
            id: "listen-2",
            params: { notifications: { resourceSubscriptions: ["file:///BAD"] } }
          ).b.sub("BAD", "\xFF".b)

          response = transport.handle_request(modern_rack_request(body))

          assert_equal 503, response[0]
          assert_equal "listen-2", JSON.parse(response[2][0])["id"]
        ensure
          transport.close
        end

        test "transport close during the acknowledgement write still sends the acknowledgement first" do
          # The stream blocks its first write, the acknowledgement, until released, so the close arrives while
          # that write is in progress and has to queue behind it on the stream's write mutex.
          reached = Queue.new
          release = Queue.new
          io = StringIO.new
          first_write = true

          io.define_singleton_method(:write) do |data|
            if first_write
              first_write = false
              reached.push(true)
              release.pop
            end
            super(data)
          end

          response = @transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { toolsListChanged: true } }),
          ))
          body_thread = Thread.new { response[2].call(io) }
          close_thread = nil

          begin
            wait_until { !reached.empty? }
            close_thread = Thread.new { @transport.close }
            wait_until_blocked_or_done(close_thread)
          ensure
            # Released whatever the waits above did, so a failed wait cannot leave the body holding
            # the stream's write mutex with the close queued behind it.
            release.push(true)
          end

          assert(body_thread.join(5), "the listen body did not finish")
          assert(close_thread.join(5), "the transport close did not finish")

          events = sse_events(io)

          assert_equal 2, events.size
          assert_equal "notifications/subscriptions/acknowledged", events[0]["method"]
          assert_equal "complete", events[1].dig("result", "resultType")
          assert_predicate io, :closed?
        end

        test "transport close before the acknowledgement closes the stream without a result" do
          # An entry in the registered-but-not-yet-acknowledged state: with no acknowledgement written,
          # a result would be the stream's first message, which SEP-2575 forbids.
          io = StringIO.new
          @transport.instance_variable_get(:@listen_subscriptions)["listen-1"] = {
            request_id: "listen-1",
            stream: io,
            filter: { toolsListChanged: true },
            resource_uris: Set.new,
            active: false,
            write_mutex: Mutex.new,
            keepalive_wakeup: ConditionVariable.new,
          }

          @transport.close

          assert_empty sse_events(io)
          assert_predicate io, :closed?
        end

        test "transport close that marks an entry closed before its acknowledgement closes the stream once" do
          # The acknowledgement waits on the stream's write mutex while the teardown marks the entry closed and closes the stream;
          # the skipped acknowledgement then leaves the close to the teardown. The write mutex the body creates is swapped at
          # registration for one the test can hold the acknowledgement on while letting the teardown through.
          reached = Queue.new
          release = Queue.new
          first_call = true
          write_mutex = Object.new
          write_mutex.define_singleton_method(:synchronize) do |&block|
            if first_call
              first_call = false
              reached.push(true)
              release.pop
            end
            block.call
          end

          registry = Class.new(Hash) do
            define_method(:[]=) do |key, subscription|
              subscription[:write_mutex] = write_mutex
              super(key, subscription)
            end
          end.new
          @transport.instance_variable_set(:@listen_subscriptions, registry)

          io = StringIO.new
          closes = 0
          io.define_singleton_method(:close) do
            closes += 1
            super()
          end

          response = @transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { toolsListChanged: true } }),
          ))
          body_thread = Thread.new { response[2].call(io) }

          begin
            wait_until { !reached.empty? }
            @transport.close
          ensure
            release.push(true)
          end

          assert(body_thread.join(5), "the listen body did not finish")
          assert_empty sse_events(io)
          assert_predicate io, :closed?
          assert_equal 1, closes
        end

        # Waits until `thread` is either blocked (asleep on a lock or queue) or finished, so the step after it
        # runs against a thread that has made its move.
        def wait_until_blocked_or_done(thread)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          until thread.status == "sleep" || thread.status == false
            flunk("thread did not block or finish") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.005)
          end
        end

        # A bus that records publishes and never delivers, proving the transport's listen delivery
        # goes through the bus rather than straight to its streams.
        class BlackHoleBus
          attr_reader :published

          def initialize
            @published = []
          end

          def publish(event)
            @published << event
          end

          def subscribe(&_listener)
            proc {}
          end
        end

        # A bus that records whether the transport called the unsubscribe callable.
        class UnsubscribeTrackingBus
          attr_reader :unsubscribed

          def initialize
            @unsubscribed = false
          end

          def publish(_event); end

          def subscribe(&_listener)
            proc { @unsubscribed = true }
          end
        end

        # A bus whose unsubscribe callable raises, proving close still tears the streams down.
        class RaisingUnsubscribeBus
          def publish(_event); end

          def subscribe(&_listener)
            proc { raise "unsubscribe boom" }
          end
        end

        # A bus whose publish raises, standing in for a broker outage.
        class RaisingPublishBus
          def publish(_event)
            raise "publish boom"
          end

          def subscribe(&_listener)
            proc {}
          end
        end

        test "subscriptions/listen delivery goes through the subscription bus" do
          bus = BlackHoleBus.new
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: bus)

          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)
          server.notify_tools_list_changed

          # The bus swallowed the event, so nothing reached the stream beyond the acknowledgement.
          assert_equal 1, sse_events(io).size
          assert_equal [Subscriptions::ToolsListChanged.new], bus.published
        ensure
          transport.close
        end

        test "events published on the subscription bus reach matching listen streams" do
          bus = SubscriptionBus.new
          server = Server.new(
            name: "listen_test",
            capabilities: { tools: { listChanged: true }, resources: { listChanged: true, subscribe: true } },
          )
          transport = StreamableHTTPTransport.new(server, subscription_bus: bus)

          tools_io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)
          resource_io = open_listen_stream(
            id: "listen-2",
            notifications: { resourceSubscriptions: ["file:///subscribed.txt"] },
            transport: transport,
          )

          # Publishing directly on the bus stands in for a change announced by another worker.
          bus.publish(Subscriptions::ToolsListChanged.new)
          bus.publish(Subscriptions::ResourceUpdated.new(uri: "file:///subscribed.txt"))
          bus.publish(Subscriptions::ResourceUpdated.new(uri: "file:///other.txt"))

          tools_events = sse_events(tools_io)
          assert_equal 2, tools_events.size
          assert_equal "notifications/tools/list_changed", tools_events[1]["method"]
          assert_equal "listen-1", tools_events[1].dig("params", "_meta", "io.modelcontextprotocol/subscriptionId")

          resource_events = sse_events(resource_io)
          assert_equal 2, resource_events.size
          assert_equal "notifications/resources/updated", resource_events[1]["method"]
          assert_equal "file:///subscribed.txt", resource_events[1].dig("params", "uri")
          assert_equal "listen-2", resource_events[1].dig("params", "_meta", "io.modelcontextprotocol/subscriptionId")
        ensure
          transport.close
        end

        test "an unknown event kind published on the subscription bus is ignored" do
          bus = SubscriptionBus.new
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: bus)

          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)

          # A newer publisher sharing the bus may emit event kinds this worker does not know.
          bus.publish(:unrecognized_event)
          bus.publish(Subscriptions::ToolsListChanged.new)

          events = sse_events(io)
          assert_equal 2, events.size
          assert_equal "notifications/tools/list_changed", events[1]["method"]
        ensure
          transport.close
        end

        test "a change published in one worker reaches listen streams another worker holds" do
          bus = SubscriptionBus.new
          notifying_server = Server.new(name: "worker_a", capabilities: { tools: { listChanged: true } })
          notifying_transport = StreamableHTTPTransport.new(notifying_server, subscription_bus: bus)
          listening_server = Server.new(name: "worker_b", capabilities: { tools: { listChanged: true } })
          listening_transport = StreamableHTTPTransport.new(listening_server, subscription_bus: bus)

          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: listening_transport)
          notifying_server.notify_tools_list_changed

          events = sse_events(io)
          assert_equal 2, events.size
          assert_equal "notifications/tools/list_changed", events[1]["method"]
          assert_equal "listen-1", events[1].dig("params", "_meta", "io.modelcontextprotocol/subscriptionId")
        ensure
          notifying_transport.close
          listening_transport.close
        end

        test "transport close unregisters its subscription bus listener" do
          bus = UnsubscribeTrackingBus.new
          transport = StreamableHTTPTransport.new(Server.new(name: "listen_test"), subscription_bus: bus)

          transport.close

          assert bus.unsubscribed
        end

        test "a raising bus unsubscribe is reported and does not stop the graceful teardown" do
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: RaisingUnsubscribeBus.new)
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)

          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, context) { reported << [error, context] }

          begin
            transport.close
          ensure
            MCP.configuration.exception_reporter = original_reporter
          end

          assert_equal ["unsubscribe boom"], reported.map { |error, _context| error.message }
          assert_equal "complete", sse_events(io).last.dig("result", "resultType")
        end

        test "a raising bus publish is reported and does not stop the local delivery" do
          # The change senders rescue on their own, so what a raising custom bus used to cost was the delivery after the publish:
          # the legacy GET streams and modern sinks of this worker never heard of the change.
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: RaisingPublishBus.new)
          io = StringIO.new
          open_sse_session(transport, io: io)

          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, context) { reported << [error, context] }

          begin
            server.notify_tools_list_changed
          ensure
            MCP.configuration.exception_reporter = original_reporter
          end

          assert_equal [["publish boom", { error: "Subscription bus publish failed" }]], reported.map { |error, context| [error.message, context] }
          methods = io.string.lines.grep(/\Adata: /).map { |line| JSON.parse(line.sub("data: ", ""))["method"] }
          assert_includes methods, "notifications/tools/list_changed"
        ensure
          transport.close
        end

        # A bus that hands the transport's listener to the test, like the reader thread of a broker that rescues nothing.
        class ListenerCapturingBus
          attr_reader :listener, :unsubscribed

          def publish(_event); end

          def subscribe(&listener)
            @listener = listener
            proc { @unsubscribed = true }
          end
        end

        test "a delivery that raises is reported instead of raised into the subscription bus" do
          bus = ListenerCapturingBus.new
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: bus)
          transport.stubs(:deliver_to_listen_subscriptions).raises(Errno::ETIMEDOUT)

          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, context) { reported << [error.class, context] }

          begin
            bus.listener.call(Subscriptions::ToolsListChanged.new)
          ensure
            MCP.configuration.exception_reporter = original_reporter
          end

          assert_equal [[Errno::ETIMEDOUT, { error: "Subscription bus delivery failed" }]], reported
        ensure
          transport.close
        end

        test "a transport that cannot be built leaves no listener on the subscription bus" do
          bus = ListenerCapturingBus.new
          StreamableHTTPTransport.any_instance.stubs(:start_reaper_thread).raises(ThreadError, "can't create Thread")

          assert_raises(ThreadError) do
            StreamableHTTPTransport.new(Server.new(name: "listen_test"), subscription_bus: bus, session_idle_timeout: 60)
          end

          assert bus.unsubscribed
        end

        # A bus that keeps the transport's listener whatever happens: its unsubscribe callable raises,
        # and with `fail_subscribe` its `subscribe` raises after registering.
        class ListenerKeepingBus
          attr_reader :listener

          def initialize(fail_subscribe: false)
            @fail_subscribe = fail_subscribe
          end

          def publish(_event); end

          def subscribe(&listener)
            @listener = listener
            raise "subscribe boom" if @fail_subscribe

            proc { raise "unsubscribe boom" }
          end
        end

        def with_exception_reporter(reporter)
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = reporter
          yield
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "a listener the bus kept after close delivers nothing to the closed transport" do
          bus = ListenerKeepingBus.new
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: bus)

          with_exception_reporter(->(_error, _context) {}) { transport.close }

          transport.expects(:deliver_event_to_listen_subscriptions).never
          bus.listener.call(Subscriptions::ToolsListChanged.new)
        ensure
          with_exception_reporter(->(_error, _context) {}) { transport.close }
        end

        test "a listener registered by a subscribe that then raised delivers nothing" do
          bus = ListenerKeepingBus.new(fail_subscribe: true)
          StreamableHTTPTransport.any_instance.expects(:deliver_event_to_listen_subscriptions).never

          error = assert_raises(RuntimeError) do
            StreamableHTTPTransport.new(Server.new(name: "listen_test"), subscription_bus: bus)
          end
          assert_equal "subscribe boom", error.message

          bus.listener.call(Subscriptions::ToolsListChanged.new)
        end

        test "a transport that cannot be built raises the cause when the bus unsubscribe raises as well" do
          bus = ListenerKeepingBus.new
          StreamableHTTPTransport.any_instance.stubs(:start_reaper_thread).raises(ThreadError, "can't create Thread")
          StreamableHTTPTransport.any_instance.expects(:deliver_event_to_listen_subscriptions).never

          reported = []
          with_exception_reporter(->(error, context) { reported << [error.message, context] }) do
            assert_raises(ThreadError) do
              StreamableHTTPTransport.new(Server.new(name: "listen_test"), subscription_bus: bus, session_idle_timeout: 60)
            end
          end

          assert_equal [["unsubscribe boom", { error: "Subscription bus unsubscribe failed" }]], reported
          bus.listener.call(Subscriptions::ToolsListChanged.new)
        end

        test "an exception reporter that raises is not raised into the subscription bus" do
          bus = ListenerCapturingBus.new
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: bus)
          transport.stubs(:deliver_to_listen_subscriptions).raises(Errno::ETIMEDOUT)

          with_exception_reporter(->(_error, _context) { raise "reporter boom" }) do
            assert_nothing_raised { bus.listener.call(Subscriptions::ToolsListChanged.new) }
          end
        ensure
          transport.close
        end

        test "an exception reporter that raises on a bus unsubscribe failure does not stop the graceful teardown" do
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: RaisingUnsubscribeBus.new)
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)

          with_exception_reporter(->(_error, _context) { raise "reporter boom" }) { transport.close }

          assert_equal "complete", sse_events(io).last.dig("result", "resultType")
        end

        test "an exception reporter that raises on a bus publish failure does not stop the local delivery" do
          server = Server.new(name: "listen_test", capabilities: { tools: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server, subscription_bus: RaisingPublishBus.new)
          io = StringIO.new
          open_sse_session(transport, io: io)

          with_exception_reporter(->(_error, _context) { raise "reporter boom" }) do
            transport.send_notification("notifications/tools/list_changed")
          end

          methods = io.string.lines.grep(/\Adata: /).map { |line| JSON.parse(line.sub("data: ", ""))["method"] }
          assert_includes methods, "notifications/tools/list_changed"
        ensure
          transport.close
        end

        test "subscription_bus must respond to publish and subscribe" do
          error = assert_raises(ArgumentError) do
            StreamableHTTPTransport.new(Server.new(name: "listen_test"), subscription_bus: Object.new)
          end
          assert_equal "subscription_bus must respond to publish and subscribe", error.message
        end

        test "subscriptions/listen streams for different subscriptions receive their own subscriptionId" do
          first = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          second = open_listen_stream(id: "listen-2", notifications: { toolsListChanged: true })

          @server.notify_tools_list_changed

          first_events = sse_events(first)
          second_events = sse_events(second)
          assert_equal "listen-1", first_events[1].dig("params", "_meta", "io.modelcontextprotocol/subscriptionId")
          assert_equal "listen-2", second_events[1].dig("params", "_meta", "io.modelcontextprotocol/subscriptionId")
        end

        test "an exception reporter that raises for a failed listen stream does not cost the other streams the notification" do
          broken = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          healthy = open_listen_stream(id: "listen-2", notifications: { toolsListChanged: true })
          broken.close

          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(_error, _context) { raise "reporter boom" }
          begin
            assert_nothing_raised { @transport.send_notification("notifications/tools/list_changed") }
          ensure
            MCP.configuration.exception_reporter = original_reporter
          end

          assert_equal "notifications/tools/list_changed", sse_events(healthy).last["method"]
          assert_equal ["listen-2"], @transport.instance_variable_get(:@listen_subscriptions).values.map { |entry| entry[:request_id] }
        end

        test "an exception reporter that raises for a failed GET stream does not cost the other sessions the notification" do
          broken = StringIO.new
          healthy = StringIO.new
          broken_session_id = open_sse_session(@transport, io: broken)
          open_sse_session(@transport, io: healthy)
          broken.close

          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(_error, _context) { raise "reporter boom" }
          begin
            assert_nothing_raised { @transport.send_notification("notifications/tools/list_changed") }
          ensure
            MCP.configuration.exception_reporter = original_reporter
          end

          assert_equal "notifications/tools/list_changed", sse_events(healthy).last["method"]
          refute @transport.instance_variable_get(:@sessions).key?(broken_session_id)
        end

        test "subscriptions/listen honors taskIds for a tasks-serving server and declaring client" do
          transport = tasks_transport
          task_id = start_task(transport)
          io = open_listen_stream(
            id: "listen-1",
            notifications: { taskIds: [task_id, task_id, "no-such-task"] },
            transport: transport,
            capabilities: TASKS_CLIENT_CAPABILITIES,
          )

          # Only a task that exists is honored, once.
          ack = sse_events(io)[0]
          assert_equal({ "taskIds" => [task_id] }, ack.dig("params", "notifications"))
        ensure
          transport.close
        end

        test "subscriptions/listen honors taskIds for the principal that created the task only" do
          transport = tasks_transport
          alice = task_principal("alice")
          bob = task_principal("bob")
          create = modern_rack_request(
            modern_body("tools/call", { name: "answer", arguments: {} }, capabilities: TASKS_CLIENT_CAPABILITIES),
          )
          create.env[MCP::Server::OAuth::ENV_KEY] = alice
          task_id = JSON.parse(transport.handle_request(create)[2][0]).dig("result", "taskId")

          streams = { alice => nil, bob => nil, nil => nil }
          streams.each_key do |principal|
            listen = modern_rack_request(
              modern_listen_body(
                id: "listen-#{principal&.subject || "anonymous"}",
                params: { notifications: { taskIds: [task_id] } },
                capabilities: TASKS_CLIENT_CAPABILITIES,
              ),
            )
            listen.env[MCP::Server::OAuth::ENV_KEY] = principal if principal
            response = transport.handle_request(listen)
            streams[principal] = StringIO.new
            response[2].call(streams[principal])
          end

          @gated_executor.run!

          assert_equal({ "taskIds" => [task_id] }, sse_events(streams[alice])[0].dig("params", "notifications"))
          assert_equal(["notifications/subscriptions/acknowledged", "notifications/tasks"], sse_events(streams[alice]).map { |event| event["method"] })
          [bob, nil].each do |other|
            events = sse_events(streams[other])

            assert_equal({}, events[0].dig("params", "notifications"))
            assert_equal(1, events.size, "another principal received the task's notification")
          end
        ensure
          transport.close
        end

        test "subscriptions/listen refuses taskIds that is not an array of strings" do
          transport = tasks_transport

          [[1, nil, {}], "task-a", nil, [["task-a"]]].each do |task_ids|
            response = transport.handle_request(modern_rack_request(
              modern_listen_body(id: "listen-1", params: { notifications: { taskIds: task_ids } }, capabilities: TASKS_CLIENT_CAPABILITIES),
            ))

            assert_equal(400, response[0], "taskIds: #{task_ids.inspect}")
            body = JSON.parse(response[2][0])
            assert_equal(-32602, body.dig("error", "code"))
            assert_equal("Invalid params: subscriptions/listen `taskIds` must be an array of strings", body.dig("error", "message"))
          end
        ensure
          transport.close
        end

        test "subscriptions/listen refuses more taskIds than MAX_TASK_ID_SUBSCRIPTIONS" do
          transport = tasks_transport
          limit = StreamableHTTPTransport::MAX_TASK_ID_SUBSCRIPTIONS
          at_limit = Array.new(limit) { |index| "task-#{index}" }

          accepted = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { taskIds: at_limit + at_limit } }, capabilities: TASKS_CLIENT_CAPABILITIES),
          ))
          refused = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-2", params: { notifications: { taskIds: at_limit + ["one-more"] } }, capabilities: TASKS_CLIENT_CAPABILITIES),
          ))

          assert_equal(200, accepted[0])
          assert_equal(400, refused[0])
          assert_equal("Invalid params: subscriptions/listen `taskIds` exceeds #{limit} ids", JSON.parse(refused[2][0]).dig("error", "message"))
        ensure
          transport.close
        end

        test "subscriptions/listen omits taskIds when the server does not serve the tasks extension" do
          io = open_listen_stream(
            id: "listen-1",
            notifications: { toolsListChanged: true, taskIds: ["task-a"] },
            capabilities: TASKS_CLIENT_CAPABILITIES,
          )

          ack = sse_events(io)[0]
          assert_equal({ "toolsListChanged" => true }, ack.dig("params", "notifications"))
        end

        test "subscriptions/listen rejects a taskIds filter without the tasks extension declared" do
          transport = tasks_transport
          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { taskIds: ["task-a"] } }),
          ))

          assert_equal(400, response[0])
          body = JSON.parse(response[2][0])
          assert_equal(-32021, body.dig("error", "code"))
          assert_equal(
            { "extensions" => { "io.modelcontextprotocol/tasks" => {} } },
            body.dig("error", "data", "requiredCapabilities"),
          )
        ensure
          transport.close
        end

        test "notifications/tasks reaches only subscriptions listening for the task id" do
          transport = tasks_transport

          task_id = start_task(transport)
          matching = open_listen_stream(
            id: "listen-match",
            notifications: { taskIds: [task_id] },
            transport: transport,
            capabilities: TASKS_CLIENT_CAPABILITIES,
          )
          other = open_listen_stream(
            id: "listen-other",
            notifications: { taskIds: ["unrelated-task"] },
            transport: transport,
            capabilities: TASKS_CLIENT_CAPABILITIES,
          )

          @gated_executor.run!

          matching_events = sse_events(matching)
          assert_equal(2, matching_events.size)
          notification = matching_events[1]
          assert_equal("notifications/tasks", notification["method"])
          assert_equal(task_id, notification.dig("params", "taskId"))
          assert_equal("completed", notification.dig("params", "status"))
          assert_equal("42", notification.dig("params", "result", "content", 0, "text"))
          assert_equal("listen-match", notification.dig("params", "_meta", "io.modelcontextprotocol/subscriptionId"))

          assert_equal(1, sse_events(other).size)
        ensure
          transport.close
        end

        test "notifications/tasks whose params crossed a bus with a String _meta carries one _meta" do
          transport = tasks_transport
          task_id = start_task(transport)
          stream = open_listen_stream(
            id: "listen-1",
            notifications: { taskIds: [task_id] },
            transport: transport,
            capabilities: TASKS_CLIENT_CAPABILITIES,
          )

          task = { "taskId" => task_id, "status" => "working", "_meta" => { "from" => "broker" } }
          transport.instance_variable_get(:@subscription_bus).publish(Subscriptions::TaskStatusChanged.new(task: task))

          frame = stream.string.lines.grep(/\Adata: /).last
          notification = JSON.parse(frame.sub("data: ", ""))
          assert_equal("notifications/tasks", notification["method"])
          assert_equal(1, frame.scan('"_meta"').size)
          assert_equal({ "io.modelcontextprotocol/subscriptionId" => "listen-1" }, notification.dig("params", "_meta"))
        ensure
          transport.close
        end

        # Keeps the records of tasks for the workers of one test.
        class TaskRecords
          def initialize
            @records = {}
          end

          def write(task_id, record, expires_in:)
            @records[task_id] = record
          end

          def read(task_id)
            @records[task_id]
          end

          def delete(task_id)
            @records.delete(task_id)
          end
        end

        test "notifications/tasks of a task another worker runs reaches a listen stream over the subscription bus" do
          bus = SubscriptionBus.new
          store = TaskRecords.new
          running = tasks_transport(subscription_bus: bus, task_store: store)
          executor = @gated_executor
          listening = tasks_transport(subscription_bus: bus, task_store: store)

          task_id = start_task(running)
          stream = open_listen_stream(
            id: "listen-1",
            notifications: { taskIds: [task_id] },
            transport: listening,
            capabilities: TASKS_CLIENT_CAPABILITIES,
          )
          assert_equal({ "taskIds" => [task_id] }, sse_events(stream)[0].dig("params", "notifications"))

          executor.run!

          events = sse_events(stream)
          assert_equal(2, events.size)
          assert_equal("notifications/tasks", events[1]["method"])
          assert_equal(task_id, events[1].dig("params", "taskId"))
          assert_equal("completed", events[1].dig("params", "status"))
          assert_equal("42", events[1].dig("params", "result", "content", 0, "text"))
          assert_equal("listen-1", events[1].dig("params", "_meta", "io.modelcontextprotocol/subscriptionId"))
        ensure
          running&.close
          listening&.close
        end

        test "a task another worker runs is followed by its owner only" do
          bus = SubscriptionBus.new
          store = TaskRecords.new
          running = tasks_transport(subscription_bus: bus, task_store: store)
          executor = @gated_executor
          listening = tasks_transport(subscription_bus: bus, task_store: store)
          response = running.handle_request(modern_rack_request(
            modern_body("tools/call", { name: "answer", arguments: {} }, capabilities: TASKS_CLIENT_CAPABILITIES),
          ).tap { |request| request.env[MCP::Server::OAuth::ENV_KEY] = task_principal("alice") })
          task_id = JSON.parse(response[2][0]).dig("result", "taskId")

          listen = lambda do |subject|
            request = modern_rack_request(
              modern_listen_body(id: "listen-" + subject, params: { notifications: { taskIds: [task_id] } }, capabilities: TASKS_CLIENT_CAPABILITIES),
            )
            request.env[MCP::Server::OAuth::ENV_KEY] = task_principal(subject)
            StringIO.new.tap { |io| listening.handle_request(request)[2].call(io) }
          end
          of_bob = listen.call("bob")
          of_alice = listen.call("alice")

          executor.run!

          assert_equal(["notifications/subscriptions/acknowledged"], sse_events(of_bob).map { |event| event["method"] })
          assert_equal(["notifications/subscriptions/acknowledged", "notifications/tasks"], sse_events(of_alice).map { |event| event["method"] })
        ensure
          running&.close
          listening&.close
        end

        test "a task another worker runs is not followed without a bus the host passed" do
          store = TaskRecords.new
          running = tasks_transport(task_store: store)
          listening = tasks_transport(task_store: store)

          task_id = start_task(running)
          stream = open_listen_stream(
            id: "listen-1",
            notifications: { taskIds: [task_id] },
            transport: listening,
            capabilities: TASKS_CLIENT_CAPABILITIES,
          )

          refute(sse_events(stream)[0].dig("params", "notifications").key?("taskIds"))
        ensure
          running&.close
          listening&.close
        end

        test "notifications/tasks never broadcasts on legacy session streams" do
          transport = tasks_transport

          # A legacy session with an open GET SSE stream, the legacy broadcast target.
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params(protocolVersion: "2025-11-25") }.to_json,
          )
          session_id = transport.handle_request(init_request)[1]["mcp-session-id"]
          get_request = create_rack_request(
            "GET",
            "/",
            { "HTTP_ACCEPT" => "text/event-stream", "HTTP_MCP_SESSION_ID" => session_id },
            nil,
          )
          legacy_io = StringIO.new
          transport.handle_request(get_request)[2].call(legacy_io)

          start_task(transport)
          @gated_executor.run!

          assert_empty(sse_events(legacy_io))
        ensure
          transport.close
        end

        test "modern POST validates the Mcp-Name header against params.taskId for tasks methods" do
          transport = tasks_transport
          task_id = start_task(transport)
          @gated_executor.run!

          mismatched = transport.handle_request(modern_rack_request(
            modern_body("tasks/get", { taskId: task_id }, capabilities: TASKS_CLIENT_CAPABILITIES),
            headers: { "HTTP_MCP_NAME" => "other-task" },
          ))
          assert_equal(400, mismatched[0])
          assert_equal(-32020, JSON.parse(mismatched[2][0]).dig("error", "code"))

          matching = transport.handle_request(modern_rack_request(
            modern_body("tasks/get", { taskId: task_id }, capabilities: TASKS_CLIENT_CAPABILITIES),
            headers: { "HTTP_MCP_NAME" => task_id },
          ))
          assert_equal(200, matching[0])
          assert_equal("completed", JSON.parse(matching[2][0]).dig("result", "status"))
        ensure
          transport.close
        end

        test "a subscriptions/listen body first called after close refuses the stream" do
          status, _headers, body = @transport.handle_request(modern_rack_request(
            modern_listen_body(id: "late", params: { notifications: { toolsListChanged: true } }),
          ))
          assert_equal 200, status
          io = StringIO.new
          closes = 0
          io.define_singleton_method(:close) do
            closes += 1
            super()
          end

          @transport.close
          @transport.expects(:start_listen_keepalive_thread).never
          body.call(io)

          assert_equal 1, closes
          assert_empty io.string
          assert_empty @transport.instance_variable_get(:@listen_subscriptions)
        end

        test "subscriptions/listen closes gracefully with a SubscriptionsListenResult on transport close" do
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })

          @transport.close

          events = sse_events(io)
          result = events.last
          assert_equal "listen-1", result["id"]
          assert_equal "listen-1", result.dig("result", "_meta", "io.modelcontextprotocol/subscriptionId")
          # `SubscriptionsListenResult` is a 2026-07-28 result, so it carries the REQUIRED `resultType`.
          assert_equal "complete", result.dig("result", "resultType")
          assert_predicate io, :closed?

          # The subscription is gone: further notifications are not delivered anywhere.
          @server.notify_tools_list_changed
          assert_equal events, sse_events(io)
        end

        test "listen teardown returns once its timeout passed behind a held write mutex" do
          # A delivery stalled in its write holds the stream's write mutex for as long as the peer leaves
          # the socket buffers full; the test holds the mutex in that delivery's place.
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          closes = 0
          io.define_singleton_method(:close) do
            closes += 1
            super()
          end
          registry = @transport.instance_variable_get(:@listen_subscriptions)
          entry = registry.values.first
          before = Thread.list

          entry[:write_mutex].lock
          begin
            teardown = Thread.new { @transport.send(:teardown_listen_subscriptions, timeout: 0.1) }

            refute_nil teardown.join(5), "the teardown did not return while the write mutex stayed held"
            assert_predicate io, :closed?
            assert_empty registry
          ensure
            entry[:write_mutex].unlock
          end

          # Released, the helper finds the stream closed and ends without a result written or a second close.
          wait_until { (Thread.list - before).empty? }
          assert_nil sse_events(io).find { |event| event.dig("result", "resultType") == "complete" }
          assert_equal 1, closes
        end

        test "listen teardown ends a stalled closing result write by closing its stream" do
          gate = Queue.new
          reached = Queue.new
          stalled = Class.new(StringIO) do
            attr_accessor :stall
            attr_reader :closes

            # Blocks like a write to a socket whose peer stopped reading, until the stream is closed from another thread.
            define_method(:write) do |data|
              return super(data) unless stall

              reached.push(true)
              gate.pop
              raise IOError, "closed stream"
            end

            define_method(:close) do
              @closes = (@closes || 0) + 1
              gate.close
              super()
            end
          end.new
          response = @transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { toolsListChanged: true } }),
          ))
          response[2].call(stalled)
          stalled.stall = true
          before = Thread.list

          begin
            teardown = Thread.new { @transport.send(:teardown_listen_subscriptions, timeout: 0.5) }

            # The helper is parked in the stalled write, with the stream still open, before the timeout runs out.
            wait_until { !reached.empty? }
            refute_predicate stalled, :closed?

            refute_nil teardown.join(5), "the teardown did not return while the result write stalled"
            assert_predicate stalled, :closed?
          ensure
            # A failed step must not leave the helper parked in the stalled write for the rest of the suite.
            gate.close
          end

          # The close ended the write, so the helper finished on its own, without closing the stream again.
          wait_until { (Thread.list - before).empty? }
          assert_nil sse_events(stalled).find { |event| event.dig("result", "resultType") == "complete" }
          assert_equal 1, stalled.closes
        end

        test "transport close reports a closing result write failing unexpectedly and still closes the other streams" do
          failing = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          healthy = open_listen_stream(id: "listen-2", notifications: { toolsListChanged: true })
          failing.define_singleton_method(:write) { |_data| raise "boom" }
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(error, context) { reported << [error, context] }

          begin
            @transport.close
          ensure
            MCP.configuration.exception_reporter = original_reporter
          end

          assert_predicate failing, :closed?
          assert_predicate healthy, :closed?
          assert_equal "complete", sse_events(healthy).last.dig("result", "resultType")
          assert_equal 1, reported.size
          assert_equal "boom", reported.first[0].message
          assert_equal({ subscription_id: "listen-1", error: "Failed to close listen stream" }, reported.first[1])
        end

        test "transport close tears down even when the exception reporter raises on a failed closing result write" do
          failing = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          healthy = open_listen_stream(id: "listen-2", notifications: { toolsListChanged: true })
          failing.define_singleton_method(:write) { |_data| raise "boom" }
          session_stream = StringIO.new
          open_sse_session(@transport, io: session_stream)
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(_error, _context) { raise "reporter failed" }

          begin
            @transport.close
          ensure
            MCP.configuration.exception_reporter = original_reporter
          end

          assert_predicate failing, :closed?
          assert_predicate healthy, :closed?
          assert_equal "complete", sse_events(healthy).last.dig("result", "resultType")
          assert_predicate session_stream, :closed?
          assert_empty @transport.instance_variable_get(:@sessions)
        end

        test "subscriptions/listen honoring reads the capability flags, not capability presence" do
          # A server declaring `tools` without `listChanged: true` promises no
          # list-changed delivery, so the acknowledgement omits the type.
          server = Server.new(name: "listen_test", capabilities: { tools: {}, resources: { listChanged: true } })
          transport = StreamableHTTPTransport.new(server)

          io = open_listen_stream(
            id: "listen-1",
            notifications: { toolsListChanged: true, resourcesListChanged: true, resourceSubscriptions: ["file:///a.txt"] },
            transport: transport,
          )

          ack = sse_events(io)[0]
          assert_equal({ "resourcesListChanged" => true }, ack.dig("params", "notifications"))
        ensure
          transport.close
        end

        test "a buffered read of the listen stream body raises guidance instead of NoMethodError" do
          response = @transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { toolsListChanged: true } }),
          ))

          error = assert_raises(RuntimeError) { response[2].first }
          assert_includes error.message, "serve_subscriptions_listen: false"

          # The cited page is a published-URL contract, like the kwarg name above.
          assert_includes error.message, "https://ruby.sdk.modelcontextprotocol.io/server/transports/"

          # Responding to `each` would make Rack classify the body as enumerable and break streaming.
          refute_respond_to response[2], :each
        end

        test "subscriptions/listen is refused as unimplemented when the transport does not serve it" do
          transport = StreamableHTTPTransport.new(@server, serve_subscriptions_listen: false)

          status, headers, body = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-1", params: { notifications: { toolsListChanged: true } }),
          ))

          assert_equal 404, status
          assert_equal "application/json", headers["content-type"]

          # The documented Rails controller pattern renders `body.first`, so the refusal must be an Array body,
          # never the streaming Proc.
          assert_kind_of Array, body
          assert_equal(-32601, JSON.parse(body.first).dig("error", "code"))
        ensure
          transport.close
        end

        test "discover stops advertising subscription capabilities when listen is not served" do
          server = Server.new(
            name: "listen_test",
            capabilities: { tools: { listChanged: true }, resources: { listChanged: true, subscribe: true } },
          )
          transport = StreamableHTTPTransport.new(server, serve_subscriptions_listen: false)

          response = transport.handle_request(modern_rack_request(modern_body("server/discover", {})))
          capabilities = JSON.parse(response[2].first).dig("result", "capabilities")

          assert_nil capabilities.dig("tools", "listChanged")
          assert_nil capabilities.dig("resources", "listChanged")
          assert_nil capabilities.dig("resources", "subscribe")
        ensure
          transport.close
        end

        test "subscriptions/listen past the concurrent stream cap is rejected with 503" do
          transport = StreamableHTTPTransport.new(@server, max_listen_subscriptions: 1)
          open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)

          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "listen-2", params: { notifications: { toolsListChanged: true } }),
          ))

          assert_equal(503, response[0])
          body = JSON.parse(response[2][0])
          assert_equal("listen-2", body["id"])
          assert_includes(body.dig("error", "message"), "maximum concurrent subscriptions/listen streams")
        ensure
          transport.close
        end

        test "subscriptions/listen serves two streams that carry the same request id" do
          # A request id is unique only among one client's own in-flight requests, and clients that number
          # their requests with a counter reach the same small integers, so two clients' listen requests may
          # carry the same id. Each gets its own stream, stamped with the id it sent.
          first = open_listen_stream(id: 1, notifications: { toolsListChanged: true })
          second = open_listen_stream(id: 1, notifications: { toolsListChanged: true })

          @server.notify_tools_list_changed

          [first, second].each do |io|
            refute_predicate io, :closed?
            events = sse_events(io)
            assert_equal ["notifications/subscriptions/acknowledged", "notifications/tools/list_changed"], events.map { |event| event["method"] }
            assert_equal [1, 1], events.map { |event| event.dig("params", "_meta", "io.modelcontextprotocol/subscriptionId") }
          end
        end

        test "transport close sends each of two streams sharing a request id its own result" do
          first = open_listen_stream(id: 1, notifications: { toolsListChanged: true })
          second = open_listen_stream(id: 1, notifications: { toolsListChanged: true })

          @transport.close

          [first, second].each do |io|
            result = sse_events(io).last
            assert_equal 1, result["id"]
            assert_equal "complete", result.dig("result", "resultType")
            assert_predicate io, :closed?
          end
        end

        test "a failed write on one of two streams sharing a request id frees only that stream" do
          first = open_listen_stream(id: 1, notifications: { toolsListChanged: true })
          second = open_listen_stream(id: 1, notifications: { toolsListChanged: true })
          first.define_singleton_method(:write) { |_data| raise Errno::EPIPE }

          @server.notify_tools_list_changed

          assert_predicate first, :closed?
          refute_predicate second, :closed?
          registry = @transport.instance_variable_get(:@listen_subscriptions)
          assert_equal 1, registry.size
          assert_same second, registry.values.first[:stream]

          # The entry that survived is the second stream's, so a further notification still reaches it.
          @server.notify_tools_list_changed

          assert_equal 2, sse_events(second).count { |event| event["method"] == "notifications/tools/list_changed" }
        end

        test "a stream whose write fails with any error of the system call is dropped and the others are served" do
          [Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Errno::ENOTCONN, Errno::ECONNABORTED, Errno::EPIPE, Errno::ECONNRESET].each do |error|
            server = Server.new(name: "test_server")
            transport = StreamableHTTPTransport.new(server, listen_keepalive_interval: nil)
            first = open_listen_stream(id: "first", notifications: { toolsListChanged: true }, transport: transport)
            second = open_listen_stream(id: "second", notifications: { toolsListChanged: true }, transport: transport)
            first.define_singleton_method(:write) { |_data| raise error }

            2.times { server.notify_tools_list_changed }

            assert_predicate first, :closed?, error.name
            assert_equal 2, sse_events(second).count { |event| event["method"] == "notifications/tools/list_changed" }, error.name
            registry = transport.instance_variable_get(:@listen_subscriptions)
            assert_equal [second], registry.values.map { |entry| entry[:stream] }, error.name
          ensure
            transport.close
          end
        end

        test "a delivery whose write fails leaves closing the stream to the path that removed its entry" do
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          registry = @transport.instance_variable_get(:@listen_subscriptions)
          subscription_key, entry = registry.first
          transport = @transport
          closes = 0

          io.define_singleton_method(:close) do
            closes += 1
            super()
          end

          # The peer went away: the keepalive loop removed the entry a moment before this write failed on the same stream.
          io.define_singleton_method(:write) do |_data|
            transport.send(:remove_listen_subscription, subscription_key)
            raise Errno::EPIPE
          end

          @server.notify_tools_list_changed

          assert_equal 0, closes, "the delivery closed a stream whose removal belonged to another path"
          assert_empty registry

          # The path that removed the entry closes the stream, once.
          @transport.send(:close_removed_listen_stream, entry)

          assert_equal 1, closes
          assert_predicate io, :closed?
        end

        test "a delivery that took an entry before its removal does not write to the removed stream" do
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          registry = @transport.instance_variable_get(:@listen_subscriptions)
          subscription_key, entry = registry.first
          written = io.string.dup

          # Holding the stream's write mutex lets the delivery take its snapshot under the registry lock and then
          # block ahead of its write, which is where a removal can land between the two.
          entry[:write_mutex].lock
          delivery = Thread.new { @server.notify_tools_list_changed }

          begin
            wait_until_blocked_or_done(delivery)
            @transport.send(:remove_listen_subscription, subscription_key)
          ensure
            entry[:write_mutex].unlock
          end

          refute_nil delivery.join(5)

          assert entry[:closed]
          assert_equal written, io.string
          assert_empty registry
        ensure
          delivery&.join(5)
        end

        test "closing a removed stream waits for a delivery already past its closed check" do
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })
          registry = @transport.instance_variable_get(:@listen_subscriptions)
          subscription_key, entry = registry.first
          gate = Queue.new
          entered_write = false
          open_at_write = nil
          # The write blocks once the delivery is inside it: past the `closed` check and holding the write mutex,
          # which is the window a removal and the close that follows it used to race into.
          io.define_singleton_method(:write) do |data|
            entered_write = true
            gate.pop
            open_at_write = !closed?
            super(data)
          end
          delivery = Thread.new { @server.notify_tools_list_changed }
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          until entered_write
            flunk("the delivery did not reach the write") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.005)
          end

          closer = Thread.new do
            @transport.send(:close_removed_listen_stream, @transport.send(:remove_listen_subscription, subscription_key))
          end
          wait_until_blocked_or_done(closer)

          assert entry[:closed]
          assert_empty registry
          refute_predicate io, :closed?, "the stream was closed under a write still in progress"

          gate << true
          refute_nil delivery.join(5)
          refute_nil closer.join(5)
          assert open_at_write, "the write ran against a closed stream"
          assert_predicate io, :closed?
          assert_includes io.string, "notifications/tools/list_changed"
        ensure
          gate&.close
          delivery&.join(5)
          closer&.join(5)
        end

        test "listen keepalive writes a comment frame outside the mutex" do
          # Register a subscription backed by a mutex-probing stream, then invoke the ping directly.
          mutex = @transport.instance_variable_get(:@mutex)
          writes = { total: 0, under_mutex: 0 }
          ping = nil
          stream = Object.new
          stream.define_singleton_method(:write) do |data|
            writes[:total] += 1
            mutex.try_lock ? mutex.unlock : writes[:under_mutex] += 1
            ping = data
          end
          stream.define_singleton_method(:flush) {}
          @transport.instance_variable_get(:@listen_subscriptions)["listen-1"] = {
            request_id: "listen-1", stream: stream, filter: {}, resource_uris: Set.new, write_mutex: Mutex.new, keepalive_wakeup: ConditionVariable.new,
          }

          @transport.send(:send_listen_keepalive_ping, "listen-1")

          assert_equal 1, writes[:total]
          assert_equal 0, writes[:under_mutex], "keepalive write must not hold @mutex"
          assert_match(/\A: ping /, ping)
        end

        test "listen keepalive frees the slot and closes the stream when the peer is gone" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: 0.01)
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)
          entry = transport.instance_variable_get(:@listen_subscriptions).values.first
          io.define_singleton_method(:write) { |_data| raise Errno::ECONNRESET }

          # The keepalive thread frees the slot first and closes the stream second, so wait for both.
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
          until transport.instance_variable_get(:@listen_subscriptions).empty? && io.closed?
            flunk("keepalive did not free the slot and close the stream for a dead peer") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.01)
          end

          assert_predicate io, :closed?

          # The removal a failed ping performs goes through the same helper as every other, so a delivery that took the entry before
          # the ping failed skips it instead of writing to the closed stream.
          assert entry[:closed], "the entry a failed ping removed was not marked closed"
        ensure
          transport.close
        end

        test "a listen stream whose reader stalls is dropped and the streams after it still get the notification" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil, stream_write_timeout: 0.1)
          stalled = open_listen_stream(id: "stalled", notifications: { toolsListChanged: true }, transport: transport)
          reading = open_listen_stream(id: "reading", notifications: { toolsListChanged: true }, transport: transport)
          reported = []
          closed_when_reported = nil
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = lambda do |error, _context|
            reported << error.class
            closed_when_reported = stalled.closed?
          end

          # A peer that stopped reading: the write blocks for as long as its socket buffers stay full.
          # The sleep stands for that block and is cut short by the transport's own deadline.
          stalled.define_singleton_method(:write) { |_data| sleep(30) }

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          transport.send_notification("notifications/tools/list_changed", nil, **{})
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          assert_operator elapsed, :<, 5
          assert_predicate stalled, :closed?
          assert_equal [reading], transport.instance_variable_get(:@listen_subscriptions).values.map { |entry| entry[:stream] }
          assert_equal 1, sse_events(reading).count { |event| event["method"] == "notifications/tools/list_changed" }
          assert_equal [StreamableHTTPTransport::StreamWriteTimeoutError], reported

          # Closed before the error left the write, so that no writer waiting on the stream's write mutex follows the cut frame.
          assert closed_when_reported
        ensure
          MCP.configuration.exception_reporter = original_reporter
          transport.close
        end

        test "a session stream whose reader stalls is dropped and the other sessions still get the broadcast" do
          transport = StreamableHTTPTransport.new(@server, stream_write_timeout: 0.1)
          streams = Array.new(2) do |index|
            init_request = create_rack_request(
              "POST",
              "/",
              { "CONTENT_TYPE" => "application/json" },
              { jsonrpc: "2.0", method: "initialize", id: "init-#{index}", params: initialize_params }.to_json,
            )
            session_id = transport.handle_request(init_request)[1]["mcp-session-id"]
            stream = StringIO.new
            transport.handle_request(create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id }))[2].call(stream)
            stream
          end
          stalled, reading = streams
          stalled.define_singleton_method(:write) { |_data| sleep(30) }

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          delivered = transport.send_notification("notifications/tools/list_changed", nil, **{})
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          assert_operator elapsed, :<, 5
          assert_equal 1, delivered
          assert_predicate stalled, :closed?
          assert_equal 1, sse_events(reading).count { |event| event["method"] == "notifications/tools/list_changed" }
          assert_equal 1, transport.instance_variable_get(:@sessions).size
        ensure
          transport.close
        end

        test "a stalled write is cut off even when the stream rescues IOError and retries" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil, stream_write_timeout: 0.1)
          stalled = open_listen_stream(id: "stalled", notifications: { toolsListChanged: true }, transport: transport)
          reading = open_listen_stream(id: "reading", notifications: { toolsListChanged: true }, transport: transport)
          stalled.define_singleton_method(:write) do |_data|
            sleep(30)
          rescue IOError
            retry
          end

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          transport.send_notification("notifications/tools/list_changed", nil, **{})
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          assert_operator elapsed, :<, 5
          assert_predicate stalled, :closed?
          assert_equal [reading], transport.instance_variable_get(:@listen_subscriptions).values.map { |entry| entry[:stream] }
          assert_equal 1, sse_events(reading).count { |event| event["method"] == "notifications/tools/list_changed" }
        ensure
          transport.close
        end

        test "a stalled stream whose close blocks as well does not hold the sender" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil, stream_write_timeout: 0.1)
          stalled = open_listen_stream(id: "stalled", notifications: { toolsListChanged: true }, transport: transport)
          reading = open_listen_stream(id: "reading", notifications: { toolsListChanged: true }, transport: transport)
          stalled.define_singleton_method(:write) { |_data| sleep(30) }
          close_attempts = 0
          stalled.define_singleton_method(:close) do
            close_attempts += 1
            sleep(30)
          end

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          transport.send_notification("notifications/tools/list_changed", nil, **{})
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          assert_operator elapsed, :<, 5
          # The close abandoned at the deadline is not waited out again by the path that then drops the stream,
          # nor by the transport's own close in the `ensure` below.
          assert_equal 1, close_attempts
          assert_equal [reading], transport.instance_variable_get(:@listen_subscriptions).values.map { |entry| entry[:stream] }
          assert_equal 1, sse_events(reading).count { |event| event["method"] == "notifications/tools/list_changed" }
        ensure
          transport.close
        end

        test "a listen stream a write deadline marked closed gets no closing result on teardown" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil, stream_write_timeout: 0.1)
          timed_out = open_listen_stream(id: "timed-out", notifications: { toolsListChanged: true }, transport: transport)
          open = open_listen_stream(id: "open", notifications: { toolsListChanged: true }, transport: transport)

          # The state a deadline leaves when the teardown took the entry before the delivery removed it
          # and the close of the stream was abandoned: marked closed, the stream still writable.
          entry = transport.instance_variable_get(:@listen_subscriptions).values.find { |subscription| subscription[:stream].equal?(timed_out) }
          entry[:write_mutex].synchronize { entry[:closed] = true }

          transport.close

          assert_empty(sse_events(timed_out).select { |event| event.key?("result") })
          assert_equal 1, sse_events(open).count { |event| event.key?("result") }
        ensure
          transport.close
        end

        test "a listen stream whose reader stalls is dropped by its keepalive" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: 0.05, stream_write_timeout: 0.1)
          stalled = open_listen_stream(id: "stalled", notifications: { toolsListChanged: true }, transport: transport)
          stalled.define_singleton_method(:write) { |_data| sleep(30) }

          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          until transport.instance_variable_get(:@listen_subscriptions).empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.02)
          end

          assert_empty transport.instance_variable_get(:@listen_subscriptions)
          assert_predicate stalled, :closed?
        ensure
          transport.close
        end

        test "a listen stream that stalls on its acknowledgement is dropped" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil, stream_write_timeout: 0.1)
          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: "stalled", params: { notifications: { toolsListChanged: true } }),
          ))
          stalled = StringIO.new
          stalled.define_singleton_method(:write) { |_data| sleep(30) }

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          response[2].call(stalled)
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          assert_operator elapsed, :<, 5
          assert_predicate stalled, :closed?
          assert_empty transport.instance_variable_get(:@listen_subscriptions)
        ensure
          transport.close
        end

        test "a server-to-client request to a session stream whose reader stalls fails and drops the session" do
          transport = StreamableHTTPTransport.new(@server, stream_write_timeout: 0.1)
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(init_request)[1]["mcp-session-id"]
          stalled = StringIO.new
          transport.handle_request(create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id }))[2].call(stalled)
          stalled.define_singleton_method(:write) { |_data| sleep(30) }

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          error = assert_raises(RuntimeError) { transport.send_request("ping", nil, session_id: session_id) }
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          assert_equal "No active stream for ping request.", error.message
          assert_operator elapsed, :<, 5
          assert_predicate stalled, :closed?
          assert_empty transport.instance_variable_get(:@sessions)
        ensure
          transport.close
        end

        test "stream_write_timeout: nil writes and closes without a deadline" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil, stream_write_timeout: nil)
          reading = open_listen_stream(id: "reading", notifications: { toolsListChanged: true }, transport: transport)
          Timeout.expects(:timeout).never

          transport.send_notification("notifications/tools/list_changed", nil, **{})
          transport.close

          assert_equal 1, sse_events(reading).count { |event| event["method"] == "notifications/tools/list_changed" }
          assert_predicate reading, :closed?
        ensure
          transport.close
        end

        test "stream_write_timeout must be a positive finite number or nil" do
          [0, -1, "10"].each do |value|
            error = assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, stream_write_timeout: value) }

            assert_equal "stream_write_timeout must be a positive finite number or nil", error.message
          end
        end

        test "listen keepalive ends with its slot when a delivery write fails" do
          # A long interval: were the thread still sleeping it out after the slot is freed, the join below would time out.
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: 30)
          before = Thread.list
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)
          keepalive_threads = Thread.list - before
          assert_equal 1, keepalive_threads.size
          wait_until_asleep(keepalive_threads)
          io.define_singleton_method(:write) do |_data|
            raise Errno::EPIPE
          end

          transport.send_notification("notifications/tools/list_changed", nil, **{})

          assert_empty transport.instance_variable_get(:@listen_subscriptions)
          assert(keepalive_threads.all? { |thread| thread.join(5) }, "the keepalive thread outlived its freed slot")
          assert_predicate io, :closed?
        ensure
          # Whatever the assertions did, the streams and their threads must not outlive the test.
          transport.close

          keepalive_threads.each do |thread|
            thread.join(5)
          end
        end

        test "listen keepalive ends with its slot on transport close" do
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: 30)
          before = Thread.list
          open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)
          open_listen_stream(id: "listen-2", notifications: { toolsListChanged: true }, transport: transport)
          keepalive_threads = Thread.list - before
          assert_equal 2, keepalive_threads.size
          wait_until_asleep(keepalive_threads)

          transport.close

          assert(keepalive_threads.all? { |thread| thread.join(5) }, "a keepalive thread outlived the transport")
        ensure
          transport.close

          keepalive_threads.each do |thread|
            thread.join(5)
          end
        end

        test "listen keepalive writes under the stream's write mutex" do
          # Holding the mutex a delivery or the closing result would hold makes the ping wait its turn,
          # so a comment frame cannot land between the bytes of another message.
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: 30)
          before = Thread.list
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)
          keepalive_threads = Thread.list - before
          subscription_key, subscription = transport.instance_variable_get(:@listen_subscriptions).first
          written_before = io.string.dup

          subscription[:write_mutex].lock
          ping_thread = Thread.new { transport.send(:send_listen_keepalive_ping, subscription_key) }
          wait_until_asleep([ping_thread])
          assert_equal written_before, io.string, "the ping must wait for the stream's write mutex"
          subscription[:write_mutex].unlock

          assert(ping_thread.join(5), "the ping did not finish once the mutex was released")
          assert_match(/\A: ping /, io.string.delete_prefix(written_before))
        ensure
          subscription[:write_mutex].unlock if subscription && subscription[:write_mutex].owned?

          transport.close

          keepalive_threads.each do |thread|
            thread.join(5)
          end
        end

        test "listen keepalive does not write once the transport marked the stream closed" do
          # Teardown marks the entry closed and writes the result under the write mutex; a ping that resolved
          # the entry just before must find the flag and skip, or a comment frame follows the final message.
          transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: 30)
          before = Thread.list
          io = open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true }, transport: transport)
          keepalive_threads = Thread.list - before
          subscription_key, subscription = transport.instance_variable_get(:@listen_subscriptions).first
          written_before = io.string.dup
          subscription[:closed] = true

          transport.send(:send_listen_keepalive_ping, subscription_key)

          assert_equal written_before, io.string
        ensure
          transport.close

          keepalive_threads.each do |thread|
            thread.join(5)
          end
        end

        # A freshly started keepalive thread may not have reached its wait yet; the removal has to land while
        # the thread is asleep for the test to say anything about waking it. The bound is generous for
        # a starved CI runner while staying far below the 30 second interval these tests use.
        def wait_until_asleep(threads)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          until threads.all? { |thread| thread.status == "sleep" }
            flunk("keepalive threads did not reach their wait") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.005)
          end
        end

        test "listen keepalive is not started when the interval is nil" do
          # The set of threads, not their count: `Thread.list` is process-wide, so a thread another test left running
          # that finishes between the two samples moves the count in the direction this assertion does not care about.
          # Only a thread that appears is evidence of a keepalive timer.
          before = Thread.list
          open_listen_stream(id: "listen-1", notifications: { toolsListChanged: true })

          assert_empty(Thread.list - before, "a nil interval must not spawn a keepalive thread")
        end

        test "listen_keepalive_interval rejects a non-positive value" do
          assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, listen_keepalive_interval: 0) }
          assert_raises(ArgumentError) { StreamableHTTPTransport.new(@server, listen_keepalive_interval: -1) }
        end

        private

        # Signals the reaper's wakeup under the transport's lock until the block holds or the timeout elapses; the signal
        # is repeated because one sent before the reaper reached its wait would be lost. Returns the final outcome.
        def wake_reaper_until(transport, timeout: 2)
          mutex = transport.instance_variable_get(:@mutex)
          wakeup = transport.instance_variable_get(:@reaper_wakeup)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

          loop do
            mutex.synchronize { wakeup.signal }
            return true if yield
            return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep(0.005)
          end
        end

        # Polls until `thread` is no longer alive or the timeout elapses; returns the final outcome.
        def wait_until_thread_dead(thread, timeout: 2)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

          loop do
            return true unless thread.alive?
            return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep(0.005)
          end
        end

        def initialize_test_session(id: "init")
          init_request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: id, params: initialize_params }.to_json,
          )
          @transport.handle_request(init_request)[1]["mcp-session-id"]
        end

        # Polls until the block is truthy; the work being awaited happens on another thread.
        def wait_until(timeout: 5)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          until yield
            flunk("Timed out waiting for condition") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.01)
          end
        end

        def open_get_stream(session_id)
          response = @transport.handle_request(create_rack_request("GET", "/", { "HTTP_MCP_SESSION_ID" => session_id }))
          response[2].call(StringIO.new)
        end

        # Until `thread` is in the wait between two keepalives, and not merely blocked on a mutex on its way there.
        def wait_until_between_keepalives(thread)
          wait_until { thread.status == "sleep" && thread.backtrace.to_a.any? { |frame| frame.match?(/[`'#](?:sleep|wait)'\z/) } }
        end

        # The keepalive threads that `transport` starts from here on.
        def record_keepalive_threads(transport)
          threads = []
          transport.define_singleton_method(:start_keepalive_thread) do |*arguments|
            super(*arguments).tap { |thread| threads << thread }
          end
          threads
        end

        # Initializes a session on `transport` and attaches a GET SSE stream to it, so
        # server-to-client requests have somewhere to go. Returns the session id.
        def open_sse_session(transport, io: StringIO.new)
          session_id = transport.handle_request(create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          ))[1]["mcp-session-id"]

          get_response = transport.handle_request(create_rack_request(
            "GET",
            "/",
            { "HTTP_MCP_SESSION_ID" => session_id },
          ))
          get_response[2].call(io) if get_response[2].is_a?(Proc)
          wait_until { transport.instance_variable_get(:@sessions).dig(session_id, :get_sse_stream) }

          session_id
        end

        # Installs a stream that records, on every write, whether `@mutex` was held at that moment.
        # `mutex.try_lock` fails while the transport still holds the lock, so a nonzero `writes[:under_mutex]`
        # means a blocking write is being performed under the lock.
        def install_mutex_probe_stream(session_id, related_request_id: nil)
          mutex = @transport.instance_variable_get(:@mutex)
          writes = { total: 0, under_mutex: 0 }
          stream = Object.new
          stream.define_singleton_method(:write) do |_data|
            writes[:total] += 1
            if mutex.try_lock
              mutex.unlock
            else
              writes[:under_mutex] += 1
            end
          end
          stream.define_singleton_method(:flush) {}
          stream.define_singleton_method(:close) {}

          session = @transport.instance_variable_get(:@sessions)[session_id]
          if related_request_id
            (session[:post_request_streams] ||= {})[related_request_id] = stream
          else
            session[:get_sse_stream] = stream
          end

          writes
        end

        # Initializes `transport` and returns its session id together with the `ServerSession`,
        # which the in-flight request id tests poll to know when a request has really started.
        def start_session(transport)
          request = create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json" },
            { jsonrpc: "2.0", method: "initialize", id: "init", params: initialize_params }.to_json,
          )
          session_id = transport.handle_request(request)[1]["mcp-session-id"]

          [session_id, transport.instance_variable_get(:@sessions)[session_id][:server_session]]
        end

        # Defines `held_tool`, which records each cancellation of its request as `[request id, reason]`, pushes to `started`
        # once running, and returns only after something is pushed to `release`, so a test can end the session mid-call.
        def define_held_tool(server, cancellations:, started:, release:)
          server.define_tool(name: "held_tool") do |server_context:|
            cancellation = server_context.cancellation
            cancellation.on_cancel { |reason| cancellations << [cancellation.request_id, reason] }
            started << true
            release.pop

            Tool::Response.new([{ type: "text", text: "done" }])
          end
        end

        # Holds the first request through the transport's `check` (a session check that passes) once it has passed, which is
        # where a `DELETE` from another connection can land before the request looks its session up.
        # Returns the queue the held request pushes to and the one that releases it.
        def hold_after_session_check(transport, check)
          checked = Queue.new
          resume = Queue.new
          held = false
          transport.define_singleton_method(check) do |*args, **kwargs|
            result = super(*args, **kwargs)
            unless held
              held = true
              checked << true
              resume.pop
            end
            result
          end

          [checked, resume]
        end

        def effect_tool_call(session_id, request_id)
          create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: request_id, method: "tools/call", params: { name: "effect", arguments: {} } }.to_json,
          )
        end

        def held_tool_call(session_id, request_id)
          create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            { jsonrpc: "2.0", id: request_id, method: "tools/call", params: { name: "held_tool", arguments: {} } }.to_json,
          )
        end

        # A `tools/call` for `victim_tool` under a caller-chosen request id, with a progress token so
        # the tool's `report_progress` has somewhere to go.
        def colliding_tool_call(session_id, request_id)
          create_rack_request(
            "POST",
            "/",
            { "CONTENT_TYPE" => "application/json", "HTTP_MCP_SESSION_ID" => session_id },
            {
              jsonrpc: "2.0",
              id: request_id,
              method: "tools/call",
              params: { name: "victim_tool", arguments: {}, _meta: { progressToken: "tok" } },
            }.to_json,
          )
        end

        def create_rack_request(method, path, headers, body = nil)
          default_accept = case method
          when "POST"
            { "HTTP_ACCEPT" => "application/json, text/event-stream" }
          when "GET"
            { "HTTP_ACCEPT" => "text/event-stream" }
          else
            {}
          end

          env = {
            "REQUEST_METHOD" => method,
            "PATH_INFO" => path,
            "rack.input" => StringIO.new(body.to_s),
          }.merge(default_accept).merge(headers)

          Rack::Request.new(env)
        end

        def create_rack_request_without_accept(method, path, headers, body = nil)
          env = {
            "REQUEST_METHOD" => method,
            "PATH_INFO" => path,
            "rack.input" => StringIO.new(body.to_s),
          }.merge(headers)

          Rack::Request.new(env)
        end

        # Builds a POST request routed to the modern path via the `MCP-Protocol-Version` header.
        # Client capabilities declaring the SEP-2663 tasks extension.
        TASKS_CLIENT_CAPABILITIES = { extensions: { MCP::Tasks::EXTENSION_ID => {} } }.freeze

        # Runs each task work block on demand so tests control when the task
        # finishes (and when its `notifications/tasks` fires).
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

        # A transport whose server answers every `tools/call` with a task
        # (SEP-2663), executing the work through `@gated_executor`.
        def tasks_transport(task_store: nil, **transport_options)
          tool = Tool.define(name: "answer") do |**|
            Tool::Response.new([{ type: "text", text: "42" }])
          end
          @gated_executor = GatedExecutor.new
          server = Server.new(
            name: "tasks_test",
            tools: [tool],
            task_augmentation: ->(_request) { true },
            task_executor: @gated_executor,
            task_store: task_store,
          )
          StreamableHTTPTransport.new(server, **transport_options)
        end

        def task_principal(subject)
          MCP::Server::OAuth::AccessToken.new(token: "token-of-#{subject}", client_id: "app", subject: subject, issuer: "https://as.example")
        end

        # Issues a task-augmented `tools/call` on the modern path and returns
        # the created `taskId` (the work stays queued in `@gated_executor`).
        def start_task(transport)
          response = transport.handle_request(modern_rack_request(
            modern_body("tools/call", { name: "answer", arguments: {} }, capabilities: TASKS_CLIENT_CAPABILITIES),
          ))
          assert_equal(200, response[0])
          body = JSON.parse(response[2][0])
          assert_equal("task", body.dig("result", "resultType"))
          body.dig("result", "taskId")
        end

        # Mirrors what a conforming modern client sends: `Mcp-Method` is required on every modern POST
        # and `Mcp-Name` on a name-bearing method whose body carries a target name, so both default to
        # the body's values. Pass `method_header: nil` / `name_header: nil` to omit one
        # (for tests of the requirement itself) or a String to send a specific value.
        def modern_rack_request(body, version: "2026-07-28", headers: {}, method_header: :from_body,
          name_header: :from_body)
          parsed = begin
            JSON.parse(body)
          rescue JSON::ParserError
            nil
          end
          parsed = nil unless parsed.is_a?(Hash)

          derived_method = method_header == :from_body ? parsed&.dig("method") : method_header
          derived_name = if name_header == :from_body
            if StreamableHTTPTransport::NAME_BEARING_METHODS.include?(parsed&.dig("method"))
              parsed.dig("params", "name") || parsed.dig("params", "uri") || parsed.dig("params", "taskId")
            end
          else
            name_header
          end

          base_headers = { "CONTENT_TYPE" => "application/json", "HTTP_MCP_PROTOCOL_VERSION" => version }
          base_headers["HTTP_MCP_METHOD"] = derived_method if derived_method
          base_headers["HTTP_MCP_NAME"] = derived_name if derived_name
          create_rack_request("POST", "/", base_headers.merge(headers), body)
        end

        # Builds a JSON-RPC body carrying the SEP-2575 modern `_meta` envelope.
        def modern_body(method, params, version: "2026-07-28", capabilities: {})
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
          }.to_json
        end

        def modern_listen_body(id:, params:, capabilities: {})
          {
            jsonrpc: "2.0",
            method: "subscriptions/listen",
            id: id,
            params: params.merge(
              _meta: {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": capabilities,
              },
            ),
          }.to_json
        end

        # Opens a `subscriptions/listen` stream on the modern path and returns the StringIO
        # backing the SSE stream (already carrying the acknowledgement event).
        def open_listen_stream(id:, notifications:, transport: @transport, capabilities: {})
          response = transport.handle_request(modern_rack_request(
            modern_listen_body(id: id, params: { notifications: notifications }, capabilities: capabilities),
          ))

          assert_equal(200, response[0])
          assert_equal("text/event-stream", response[1]["content-type"])

          io = StringIO.new
          response[2].call(io)
          io
        end

        # Parses every `data:` event written to an SSE StringIO.
        def sse_events(io)
          io.string.scan(/^data: (.+)$/).map { |match| JSON.parse(match[0]) }
        end
      end
    end
  end
end
