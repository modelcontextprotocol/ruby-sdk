# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    module Transports
      class StdioTransportTest < ActiveSupport::TestCase
        include InstrumentationTestHelper
        include InitializeParamsTestHelper

        setup do
          configuration = MCP::Configuration.new
          configuration.instrumentation_callback = instrumentation_helper.callback
          @server = Server.new(name: "test_server", configuration: configuration)
          @transport = StdioTransport.new(@server)
        end

        test "initializes with server and closed state" do
          server = @transport.instance_variable_get(:@server)
          assert_equal @server.object_id, server.object_id
          refute @transport.instance_variable_get(:@open)
        end

        test "processes JSON-RPC requests from stdin and sends responses to stdout" do
          request = {
            jsonrpc: "2.0",
            method: "ping",
            id: "123",
          }
          input = StringIO.new(JSON.generate(request) + "\n")
          output = StringIO.new

          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output

            thread = Thread.new { @transport.open }
            sleep(0.1)
            @transport.close
            thread.join

            response = JSON.parse(output.string, symbolize_names: true)
            assert_equal("2.0", response[:jsonrpc])
            assert_equal("123", response[:id])
            assert_equal({}, response[:result])
            refute(@transport.instance_variable_get(:@open))
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "sends string responses to stdout" do
          output = StringIO.new
          original_stdout = $stdout

          begin
            $stdout = output
            @transport.send_response("test response")
            assert_equal("test response\n", output.string)
          ensure
            $stdout = original_stdout
          end
        end

        test "sends JSON responses to stdout" do
          output = StringIO.new
          original_stdout = $stdout

          begin
            $stdout = output
            response = { key: "value" }
            @transport.send_response(response)
            assert_equal(JSON.generate(response) + "\n", output.string)
          ensure
            $stdout = original_stdout
          end
        end

        test "handles valid JSON-RPC requests" do
          request = {
            jsonrpc: "2.0",
            method: "ping",
            id: "123",
          }
          output = StringIO.new
          original_stdout = $stdout

          begin
            $stdout = output
            @transport.send(:handle_request, JSON.generate(request))
            response = JSON.parse(output.string, symbolize_names: true)
            assert_equal("2.0", response[:jsonrpc])
            refute(response.key?(:id))
            assert_nil(response[:result])
          ensure
            $stdout = original_stdout
          end
        end

        test "open creates a ServerSession and processes requests through it" do
          request = {
            jsonrpc: "2.0",
            method: "initialize",
            id: "1",
            params: {
              protocolVersion: "2025-11-25",
              capabilities: {},
              clientInfo: { name: "stdio-client", version: "1.0" },
            },
          }
          input = StringIO.new(JSON.generate(request) + "\n")
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.open

            # Verify a session was created.
            session = @transport.instance_variable_get(:@session)
            assert_instance_of(ServerSession, session)

            # Verify client info was stored on the session, not on the server.
            assert_equal({ name: "stdio-client", version: "1.0" }, session.client)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "open passes a request to the session without a keyword argument warning" do
          request = { jsonrpc: "2.0", method: "ping", id: "1" }
          input = StringIO.new(JSON.generate(request) + "\n")
          original_stdin = $stdin
          original_deprecated = Warning[:deprecated]

          begin
            $stdin = input
            Warning[:deprecated] = true

            _out, err = capture_io { @transport.open }

            assert_empty(err)
          ensure
            $stdin = original_stdin
            Warning[:deprecated] = original_deprecated
          end
        end

        test "open handles a malformed JSON-RPC batch element and emits an error response" do
          input = StringIO.new("[[]]\n")
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.open

            response = JSON.parse(output.string, symbolize_names: true)
            refute(response.key?(:id))
            assert_equal(-32600, response[:error][:code])
            assert_equal("Invalid Request", response[:error][:message])
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "open answers a frame whose JSON key is not valid UTF-8 with -32700 and keeps reading" do
          # `JSON.parse` with `symbolize_names` raises `EncodingError` for such a key, which ended the loop.
          # The frames are read as bytes here, so the key reaches the parser whatever `String#strip` does.
          frames = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"k\xFF\":1}\n" \
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n"
          input = StringIO.new(frames.b)
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.open

            responses = output.string.lines.map { |line| JSON.parse(line, symbolize_names: true) }
            assert_equal(-32700, responses[0][:error][:code])
            assert_equal({ jsonrpc: "2.0", id: 2, result: {} }, responses[1])
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "rejects duplicate initialize on the same stdio session with -32600" do
          first = {
            jsonrpc: "2.0",
            method: "initialize",
            id: "first",
            params: {
              protocolVersion: "2025-11-25",
              capabilities: {},
              clientInfo: { name: "original", version: "1.0" },
            },
          }
          second = {
            jsonrpc: "2.0",
            method: "initialize",
            id: "second",
            params: {
              protocolVersion: "2024-11-05",
              capabilities: {},
              clientInfo: { name: "intruder", version: "9.9" },
            },
          }
          input = StringIO.new("#{JSON.generate(first)}\n#{JSON.generate(second)}\n")
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.open

            lines = output.string.lines
            assert_equal(2, lines.length)
            first_response = JSON.parse(lines[0], symbolize_names: true)
            second_response = JSON.parse(lines[1], symbolize_names: true)

            assert_equal("first", first_response[:id])
            refute_nil(first_response[:result])

            assert_equal("second", second_response[:id])
            assert_equal(-32600, second_response[:error][:code])
            assert_equal("Invalid Request", second_response[:error][:message])

            session = @transport.instance_variable_get(:@session)
            assert_equal({ name: "original", version: "1.0" }, session.client)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "open serves a frame holding an invalid byte in a value and keeps reading" do
          frames = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":{\"x\":\"\xFF\"}}\n" \
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n"
          input = StringIO.new(frames.dup.force_encoding(Encoding::UTF_8))
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.open

            responses = output.string.lines.map { |line| JSON.parse(line, symbolize_names: true) }
            assert_equal({ jsonrpc: "2.0", id: 1, result: {} }, responses[0])
            assert_equal({ jsonrpc: "2.0", id: 2, result: {} }, responses[1])
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "open answers a tool that raises AbstractMethodError with an internal error and keeps reading" do
          @server.define_tool(name: "not_implemented") { |**| raise AbstractMethodError, "later" }
          frames = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"not_implemented\"}}\n" \
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n"
          input = StringIO.new(frames)
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.open

            responses = output.string.lines.map { |line| JSON.parse(line, symbolize_names: true) }
            assert_equal(-32603, responses[0].dig(:error, :code))
            assert_equal({ jsonrpc: "2.0", id: 2, result: {} }, responses[1])
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "open answers a frame starting with an invalid byte with -32700 and keeps reading" do
          frames = "\xFF[]\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n"
          input = StringIO.new(frames.dup.force_encoding(Encoding::UTF_8))
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.open

            responses = output.string.lines.map { |line| JSON.parse(line, symbolize_names: true) }
            assert_equal(JsonRpcHandler::ErrorCode::PARSE_ERROR, responses[0][:error][:code])
            assert_equal({ jsonrpc: "2.0", id: 2, result: {} }, responses[1])
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "handles invalid JSON requests" do
          invalid_json = "invalid json"
          output = StringIO.new
          original_stdout = $stdout

          begin
            $stdout = output
            @transport.send(:handle_request, invalid_json)
            response = JSON.parse(output.string, symbolize_names: true)
            assert_equal("2.0", response[:jsonrpc])
            refute(response.key?(:id))
            assert_equal(-32600, response[:error][:code])
            assert_equal("Invalid Request", response[:error][:message])
            assert_equal("Request must be an array or a hash", response[:error][:data])
          ensure
            $stdout = original_stdout
          end
        end

        test "send_request sends request to stdout and waits for response" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            # Send response from client in a thread.
            responder = Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              request = JSON.parse(output.string.lines.first, symbolize_names: true)
              response = {
                jsonrpc: "2.0",
                id: request[:id],
                result: { content: "test response" },
              }
              writer.puts(response.to_json)
              writer.flush
            end

            result = @transport.send_request("test/method", { param: "value" })

            assert_equal({ content: "test response" }, result)

            # Verify request was sent.
            request = JSON.parse(output.string.lines.first, symbolize_names: true)
            assert_equal("2.0", request[:jsonrpc])
            assert_equal("test/method", request[:method])
            assert_equal({ param: "value" }, request[:params])
            assert(request[:id])
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            join_responder(responder)
            begin
              writer.close
            rescue
              nil
            end
            begin
              reader.close
            rescue
              nil
            end
          end
        end

        test "send_request reads a client reply holding an invalid byte in a value" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            responder = Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              request = JSON.parse(output.string.lines.first, symbolize_names: true)
              writer.write("{\"jsonrpc\":\"2.0\",\"id\":\"#{request[:id]}\",\"result\":{\"x\":\"\xFF\"}}\n".b)
              writer.flush
            end

            result = @transport.send_request("test/method")

            assert_equal("\xFF".b, result[:x].b)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            join_responder(responder)
            writer.close
            reader.close
          end
        end

        test "send_request raises on error response from client" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            responder = Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              request = JSON.parse(output.string.lines.first, symbolize_names: true)
              error_response = {
                jsonrpc: "2.0",
                id: request[:id],
                error: { code: -1, message: "User rejected sampling request" },
              }
              writer.puts(error_response.to_json)
              writer.flush
            end

            error = assert_raises(StandardError) do
              @transport.send_request("sampling/createMessage", { messages: [] })
            end

            assert_equal("Client returned an error for sampling/createMessage request (code: -1): User rejected sampling request", error.message)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            join_responder(responder)
            begin
              writer.close
            rescue
              nil
            end
            begin
              reader.close
            rescue
              nil
            end
          end
        end

        test "send_request serves a batch that arrives while it waits, and the batch locks the era" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)
            server = @transport.instance_variable_get(:@server)
            @transport.instance_variable_set(:@session, ServerSession.new(server: server, transport: @transport))

            Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              request = JSON.parse(output.string.lines.first, symbolize_names: true)
              writer.puts([modern_tools_list_request(id: 50)].to_json)
              writer.puts({ jsonrpc: "2.0", id: request[:id], result: { roots: [] } }.to_json)
              writer.flush
            end

            assert_equal({ roots: [] }, @transport.send_request("roots/list"))

            answer = JSON.parse(output.string.lines[1], symbolize_names: true)
            assert_equal [50, false], [answer[:id], answer.key?(:error)]
            assert_equal :modern, session_era
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            writer.close
            reader.close
          end
        end

        test "send_request raises a client error whose error member is not an object" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            responder = Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              request = JSON.parse(output.string.lines.first, symbolize_names: true)
              writer.puts({ jsonrpc: "2.0", id: request[:id], error: [1, 2] }.to_json)
              writer.flush
            end

            error = assert_raises(StandardError) do
              @transport.send_request("sampling/createMessage", { messages: [] })
            end

            assert_instance_of(StandardError, error)
            assert_equal("Client returned an error for sampling/createMessage request (code: ): ", error.message)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            join_responder(responder)
            writer.close
            reader.close
          end
        end

        test "send_request answers a non-object frame and keeps waiting for its response" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            responder = Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              request = JSON.parse(output.string.lines.first, symbolize_names: true)
              writer.puts("[]")
              writer.puts({ jsonrpc: "2.0", id: request[:id], result: { content: "test response" } }.to_json)
              writer.flush
            end

            result = @transport.send_request("test/method")

            assert_equal({ content: "test response" }, result)
            reply = JSON.parse(output.string.lines[1], symbolize_names: true)
            assert_equal(JsonRpcHandler::ErrorCode::INVALID_REQUEST, reply.dig(:error, :code))
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            join_responder(responder)
            writer.close
            reader.close
          end
        end

        [nil, false].each do |member|
          test "send_request raises a client error whose error member is #{member.inspect}" do
            reader, writer = IO.pipe
            output = StringIO.new
            original_stdin = $stdin
            original_stdout = $stdout

            begin
              $stdin = reader
              $stdout = output
              @transport.instance_variable_set(:@open, true)

              responder = Thread.new do
                sleep(0.05) # Wait for request to be written to `StringIO`.
                request = JSON.parse(output.string.lines.first, symbolize_names: true)
                writer.puts({ jsonrpc: "2.0", id: request[:id], error: member }.to_json)
                writer.flush
              end

              error = assert_raises(StandardError) do
                @transport.send_request("sampling/createMessage", { messages: [] })
              end

              assert_instance_of(StandardError, error)
              assert_equal("Client returned an error for sampling/createMessage request (code: ): ", error.message)
            ensure
              $stdin = original_stdin
              $stdout = original_stdout
              join_responder(responder)
              writer.close
              reader.close
            end
          end

          test "send_request raises a client error for a reply with a result and an error member that is #{member.inspect}" do
            reader, writer = IO.pipe
            output = StringIO.new
            original_stdin = $stdin
            original_stdout = $stdout

            begin
              $stdin = reader
              $stdout = output
              @transport.instance_variable_set(:@open, true)

              responder = Thread.new do
                sleep(0.05) # Wait for request to be written to `StringIO`.
                request = JSON.parse(output.string.lines.first, symbolize_names: true)
                writer.puts({ jsonrpc: "2.0", id: request[:id], result: { content: "test response" }, error: member }.to_json)
                writer.flush
              end

              error = assert_raises(StandardError) do
                @transport.send_request("sampling/createMessage", { messages: [] })
              end

              assert_instance_of(StandardError, error)
              assert_equal("Client returned an error for sampling/createMessage request (code: ): ", error.message)
            ensure
              $stdin = original_stdin
              $stdout = original_stdout
              join_responder(responder)
              writer.close
              reader.close
            end
          end
        end

        test "send_request reports a client reply whose JSON key is not valid UTF-8 as a parse failure" do
          reader, writer = IO.pipe

          # Read as bytes, so the key reaches the parser whatever `String#strip` does.
          reader.binmode
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout
          reported = []
          original_reporter = @server.configuration.exception_reporter

          begin
            @server.configuration.exception_reporter = ->(e, context) { reported << [e.class, context] }
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            writer.write("{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"k\xFF\":1}}\n".b)
            writer.flush

            assert_raises(EncodingError) { @transport.send_request("test/method") }
            assert_equal([[EncodingError, { error: "Failed to parse response" }]], reported)
          ensure
            @server.configuration.exception_reporter = original_reporter
            $stdin = original_stdin
            $stdout = original_stdout
            writer.close
            reader.close
          end
        end

        test "send_request does not double-report intentional raises via exception_reporter" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout
          reported_errors = []
          original_reporter = MCP.configuration.exception_reporter

          begin
            MCP.configuration.exception_reporter = ->(e, ctx) { reported_errors << [e, ctx] }
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            responder = Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              request = JSON.parse(output.string.lines.first, symbolize_names: true)
              error_response = {
                jsonrpc: "2.0",
                id: request[:id],
                error: { code: -1, message: "rejected" },
              }
              writer.puts(error_response.to_json)
              writer.flush
            end

            assert_raises(StandardError) do
              @transport.send_request("sampling/createMessage", { messages: [] })
            end

            assert_empty(reported_errors)
          ensure
            MCP.configuration.exception_reporter = original_reporter
            $stdin = original_stdin
            $stdout = original_stdout
            join_responder(responder)
            begin
              writer.close
            rescue
              nil
            end
            begin
              reader.close
            rescue
              nil
            end
          end
        end

        test "send_request processes interleaved requests via session" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            # Initialize a session so @session is set.
            session = MCP::ServerSession.new(server: @server, transport: @transport)
            @transport.instance_variable_set(:@session, session)

            responder = Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              request = JSON.parse(output.string.lines.first, symbolize_names: true)

              # Send an interleaved ping request before the response.
              ping = { jsonrpc: "2.0", method: "ping", id: "ping-1" }
              writer.puts(ping.to_json)
              writer.flush

              sleep(0.05) # Wait for the ping to be processed.

              # Then send the actual response.
              response = {
                jsonrpc: "2.0",
                id: request[:id],
                result: { content: "done" },
              }
              writer.puts(response.to_json)
              writer.flush
            end

            result = @transport.send_request("test/method", { param: "value" })

            assert_equal({ content: "done" }, result)

            # Verify the interleaved ping was handled (response sent to output).
            lines = output.string.lines
            ping_response = lines.find { |l| l.include?("ping-1") }
            assert(ping_response, "Interleaved ping request should have been handled")
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            join_responder(responder)
            begin
              writer.close
            rescue
              nil
            end
            begin
              reader.close
            rescue
              nil
            end
          end
        end

        test "send_request hands a reply to the outer request when the client answers nested requests out of order" do
          reader, writer = IO.pipe
          output_reader, output_writer = IO.pipe
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output_writer
            @transport.instance_variable_set(:@open, true)
            session = MCP::ServerSession.new(server: @server, transport: @transport)
            @transport.instance_variable_set(:@session, session)

            results = {}
            transport = @transport
            @server.define_tool(name: "ask") do |tag:, server_context:|
              results[tag] = transport.send_request("roots/list", { tag: tag })
              Tool::Response.new([{ type: "text", text: tag }])
            end

            client = Thread.new do
              read = -> { JSON.parse(output_reader.gets, symbolize_names: true) }
              writer.puts({ jsonrpc: "2.0", id: "b", method: "tools/call", params: { name: "ask", arguments: { tag: "b" } } }.to_json)
              writer.flush
              outer = read.call
              inner = read.call

              # The client answers the outer request first, then the nested one.
              writer.puts({ jsonrpc: "2.0", id: outer[:id], result: { roots: ["outer"] } }.to_json)
              writer.puts({ jsonrpc: "2.0", id: inner[:id], result: { roots: ["inner"] } }.to_json)
              writer.flush
              read.call # the response to tools/call "b"
            end

            result = Timeout.timeout(5) { @transport.send_request("roots/list", { tag: "a" }) }
            tool_response = Timeout.timeout(5) { client.value }

            assert_equal({ roots: ["outer"] }, result)
            assert_equal({ roots: ["inner"] }, results["b"])
            assert_equal "b", tool_response[:id]
            refute tool_response.key?(:error)
            assert_empty(@transport.instance_variable_get(:@client_replies))
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            [writer, reader, output_writer, output_reader].each { |io| io.close rescue nil }
          end
        end

        test "send_request answers a client request that has the id it waits for" do
          reader, writer = IO.pipe
          output_reader, output_writer = IO.pipe
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output_writer
            @transport.instance_variable_set(:@open, true)

            client = Thread.new do
              id = JSON.parse(output_reader.gets, symbolize_names: true)[:id]
              writer.puts({ jsonrpc: "2.0", id: id, method: "ping" }.to_json)
              writer.puts({ jsonrpc: "2.0", id: id, result: { roots: [] } }.to_json)
              JSON.parse(output_reader.gets, symbolize_names: true)
            end

            result = Timeout.timeout(5) { @transport.send_request("roots/list") }

            assert_equal({ roots: [] }, result)
            assert_equal({}, Timeout.timeout(5) { client.value }[:result])
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            [writer, reader, output_writer, output_reader].each { |io| io.close rescue nil }
          end
        end

        test "send_request raises and handles each frame once when a handler closes the transport" do
          reader, writer = IO.pipe
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = StringIO.new
            @transport.instance_variable_set(:@open, true)
            session = MCP::ServerSession.new(server: @server, transport: @transport)
            @transport.instance_variable_set(:@session, session)

            calls = []
            nested_error = nil
            transport = @transport
            @server.define_tool(name: "ask") do
              calls << "ask"
              transport.send_request("roots/list")
            rescue => e
              nested_error = e
              Tool::Response.new([])
            end
            @server.define_tool(name: "stop") do
              calls << "stop"
              transport.close
              Tool::Response.new([])
            end

            ["ask", "stop"].each do |name|
              writer.puts({ jsonrpc: "2.0", id: name, method: "tools/call", params: { name: name } }.to_json)
            end

            error = assert_raises(RuntimeError) do
              Timeout.timeout(5) { @transport.send_request("roots/list") }
            end

            closed = "Transport closed while waiting for response to roots/list request."
            assert_equal(closed, error.message)
            assert_equal(closed, nested_error.message)
            assert_equal(["ask", "stop"], calls)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            [writer, reader].each { |io| io.close rescue nil }
          end
        end

        test "send_response keeps the message of another thread out of a message that is written in pieces" do
          written = "".dup
          started = Queue.new
          output = StringIO.new
          output.define_singleton_method(:puts) do |text|
            written << text[0, text.size / 2]
            started << true
            sleep(0.1)
            written << text[(text.size / 2)..-1] << "\n"
          end
          original_stdout = $stdout

          begin
            $stdout = output
            first = Thread.new { @transport.send_response({ jsonrpc: "2.0", id: 1, result: { text: "x" * 100 } }) }
            started.pop
            second = Thread.new { @transport.send_response({ jsonrpc: "2.0", method: "notifications/tools/list_changed" }) }
            [first, second].each(&:join)
          ensure
            $stdout = original_stdout
          end

          assert_equal([1, nil], written.lines.map { |line| JSON.parse(line)["id"] })
        end

        test "open runs no frame that it reads after the transport was closed" do
          calls = 0
          @server.define_tool(name: "count") do |**|
            calls += 1
            Tool::Response.new([])
          end
          stdin_read, stdin_write = IO.pipe
          stdout_read, stdout_write = IO.pipe
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = stdin_read
            $stdout = stdout_write
            thread = Thread.new { @transport.open }
            stdin_write.puts(JSON.generate({ jsonrpc: "2.0", id: 1, method: "ping" }))
            assert_equal({ jsonrpc: "2.0", id: 1, result: {} }, JSON.parse(stdout_read.gets, symbolize_names: true))

            @transport.close
            stdin_write.puts(JSON.generate({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "count", arguments: {} } }))

            assert(thread.join(5), "open did not return")
            stdout_write.close
            assert_nil(stdout_read.gets)
            assert_equal(0, calls)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            [stdin_read, stdin_write, stdout_read, stdout_write].each { |io| io.close unless io.closed? }
          end
        end

        test "send_request runs no frame that it reads after the transport was closed" do
          calls = 0
          @server.define_tool(name: "count") do |**|
            calls += 1
            Tool::Response.new([])
          end
          transport = @transport
          frame = JSON.generate({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "count", arguments: {} } }) + "\n"
          input = Object.new
          input.define_singleton_method(:gets) do |*|
            transport.close
            frame
          end
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            error = assert_raises(RuntimeError) { @transport.send_request("roots/list") }

            assert_equal("Transport closed while waiting for response to roots/list request.", error.message)
            assert_equal(0, calls)
            assert_equal(1, output.string.lines.size)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "open runs no message of a batch after a message before it closed the transport" do
          calls = []
          transport = @transport
          @server.define_tool(name: "count") do |**|
            calls << "count"
            Tool::Response.new([])
          end
          @server.define_tool(name: "stop") do |**|
            calls << "stop"
            transport.close
            Tool::Response.new([])
          end
          call = ->(id, name) { { jsonrpc: "2.0", id: id, method: "tools/call", params: { name: name, arguments: {} } } }

          responses = run_transport_session([
            [call.call(1, "count"), call.call(2, "stop"), call.call(3, "count"), { jsonrpc: "2.0", method: "notifications/initialized" }],
            call.call(4, "count"),
          ])

          assert_equal(["count", "stop"], calls)
          assert_equal(1, responses.size)
          assert_equal([1, 2], responses[0].map { |response| response[:id] })
          assert_equal([false, false], responses[0].map { |response| response.key?(:error) })
        end

        test "open answers the frame whose handler closed the transport and runs no frame after it" do
          calls = []
          transport = @transport
          @server.define_tool(name: "count") do |**|
            calls << "count"
            Tool::Response.new([])
          end
          @server.define_tool(name: "stop") do |**|
            calls << "stop"
            transport.close
            Tool::Response.new([])
          end
          call = ->(id, name) { { jsonrpc: "2.0", id: id, method: "tools/call", params: { name: name, arguments: {} } } }

          responses = run_transport_session([call.call(1, "stop"), call.call(2, "count")])

          assert_equal(["stop"], calls)
          assert_equal([1], responses.map { |response| response[:id] })
        end

        test "send_request raises when transport is closed while waiting" do
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            @transport.instance_variable_set(:@open, true)

            # Close transport while waiting for response.
            Thread.new do
              sleep(0.05) # Wait for request to be written to `StringIO`.
              @transport.instance_variable_set(:@open, false)
              writer.close
            end

            error = assert_raises(RuntimeError) do
              @transport.send_request("sampling/createMessage", { messages: [] })
            end

            assert_equal("Transport closed while waiting for response to sampling/createMessage request.", error.message)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            begin
              writer.close
            rescue IOError
              nil
            end
            begin
              reader.close
            rescue IOError
              nil
            end
          end
        end

        test "raises ArgumentError when max_line_bytes is not a positive Integer" do
          [nil, 0, -1, 1.5, "1024"].each do |invalid|
            error = assert_raises(ArgumentError) do
              StdioTransport.new(@server, max_line_bytes: invalid)
            end
            assert_equal("max_line_bytes must be a positive Integer", error.message)
          end
        end

        test "open stops and reports when a stdin frame exceeds max_line_bytes without a newline" do
          transport = StdioTransport.new(@server, max_line_bytes: 64)
          input = StringIO.new("A" * 200) # No newline: an unbounded frame.
          output = StringIO.new

          reported = []
          original_stdin = $stdin
          original_stdout = $stdout
          original_reporter = @server.configuration.exception_reporter

          begin
            $stdin = input
            $stdout = output
            @server.configuration.exception_reporter = ->(e, ctx) { reported << [e, ctx] }

            transport.open

            refute(transport.instance_variable_get(:@open))
            assert_equal(1, reported.size)
            error, _ctx = reported.first
            assert_instance_of(RequestHandlerError, error)
            assert_match(/exceeds 64 bytes without a newline/, error.message)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
            @server.configuration.exception_reporter = original_reporter
          end
        end

        test "open processes a valid final frame that ends at EOF without a trailing newline" do
          request = { jsonrpc: "2.0", method: "ping", id: "eof" }
          input = StringIO.new(JSON.generate(request)) # No trailing newline.
          output = StringIO.new

          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output

            @transport.open

            response = JSON.parse(output.string, symbolize_names: true)
            assert_equal("eof", response[:id])
            assert_equal({}, response[:result])
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "open answers a request whose reply cannot be encoded with Internal error and keeps serving" do
          reported = []
          original_reporter = MCP.configuration.exception_reporter
          MCP.configuration.exception_reporter = ->(e, _context) { reported << e.class }
          server = Server.new(name: "test_server")
          server.define_tool(name: "invalid_text") do
            Tool::Response.new([{ type: "text", text: "\xFF".dup.force_encoding(Encoding::UTF_8) }])
          end
          @transport = StdioTransport.new(server)

          responses = run_transport_session([
            initialize_request(id: 1),
            { jsonrpc: "2.0", method: "notifications/initialized" },
            { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "invalid_text", arguments: {} } },
            { jsonrpc: "2.0", id: 3, method: "ping" },
          ])

          assert_equal(
            { jsonrpc: "2.0", id: 2, error: { code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR, message: "Internal error" } },
            responses[1],
          )
          assert_equal({ jsonrpc: "2.0", id: 3, result: {} }, responses[2])
          assert_equal([JSON::GeneratorError], reported)
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        test "open reports a reply that cannot be encoded through the exception reporter of the server configuration" do
          reported = []
          configuration = MCP::Configuration.new
          configuration.exception_reporter = ->(e, _context) { reported << e.class }
          server = Server.new(name: "test_server", configuration: configuration)
          server.define_tool(name: "invalid_text") do
            Tool::Response.new([{ type: "text", text: "\xFF".dup.force_encoding(Encoding::UTF_8) }])
          end
          @transport = StdioTransport.new(server)

          run_transport_session([
            initialize_request(id: 1),
            { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "invalid_text", arguments: {} } },
          ])

          assert_equal([JSON::GeneratorError], reported)
        end

        test "open answers a frame whose parse fails unexpectedly without the id of the previous frame" do
          # The parser raises `EncodingError` rather than `JSON::ParserError` for a key that is not valid UTF-8.
          # The frames are read as bytes, so the key reaches the parser whatever `String#strip` does.
          bad = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\",\"params\":{\"k\xFF\":1}}"
          frames = [
            JSON.generate(initialize_request(id: 1)),
            JSON.generate({ jsonrpc: "2.0", method: "notifications/initialized" }),
            JSON.generate({ jsonrpc: "2.0", id: 3, method: "ping" }),
            bad,
            JSON.generate({ jsonrpc: "2.0", method: "notifications/initialized" }),
            bad,
            JSON.generate({ jsonrpc: "2.0", id: 4, method: "ping" }),
          ]
          input = StringIO.new((frames.join("\n") + "\n").b)
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            @transport.open
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end

          # Each bad frame gets one error without an id, whichever code it carries: Internal error here, or the parse
          # error once the parser's `EncodingError` is answered as one.
          responses = output.string.each_line.map { |line| JSON.parse(line, symbolize_names: true) }.drop(1)
          assert_equal([3, nil, nil, 4], responses.map { |response| response[:id] })
          assert_equal([false, true, true, false], responses.map { |response| response.key?(:error) })
        end

        test "open answers a batch whose reply cannot be encoded with Internal error and the item's id" do
          server = Server.new(name: "test_server")
          server.define_tool(name: "invalid_text") do
            Tool::Response.new([{ type: "text", text: "\xFF".dup.force_encoding(Encoding::UTF_8) }])
          end
          @transport = StdioTransport.new(server)

          responses = run_transport_session([
            initialize_request(id: 1),
            { jsonrpc: "2.0", method: "notifications/initialized" },
            [{ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "invalid_text", arguments: {} } }],
            { jsonrpc: "2.0", id: 3, method: "ping" },
          ])

          assert_equal(
            { jsonrpc: "2.0", id: 2, error: { code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR, message: "Internal error" } },
            responses[1],
          )
          assert_equal({ jsonrpc: "2.0", id: 3, result: {} }, responses[2])
        end

        test "send_request raises when a response frame exceeds max_line_bytes without a newline" do
          transport = StdioTransport.new(@server, max_line_bytes: 64)
          input = StringIO.new("A" * 200) # No newline: an unbounded frame.
          output = StringIO.new

          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output
            transport.instance_variable_set(:@open, true)

            error = assert_raises(RequestHandlerError) do
              transport.send_request("sampling/createMessage", { messages: [] })
            end

            assert_match(/exceeds 64 bytes without a newline/, error.message)
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        test "locks the legacy era on a successful initialize and rejects a later modern envelope" do
          responses = run_transport_session([
            initialize_request(id: 1),
            modern_tools_list_request(id: 2),
          ])

          refute responses[0].key?(:error)
          assert_equal :legacy, session_era
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, responses[1].dig(:error, :code)
        end

        test "initialize requesting 2026-07-28 is counter-offered 2025-11-25 and locks the legacy era" do
          # Per the SEP-2575 era model, the handshake never lands on a modern version; the connection proceeds on
          # the legacy lifecycle it selected, so a later modern envelope is still rejected.
          responses = run_transport_session([
            initialize_request(id: 1, protocol_version: "2026-07-28"),
            modern_tools_list_request(id: 2),
          ])

          assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, responses[0].dig(:result, :protocolVersion)
          assert_equal :legacy, session_era
          assert_equal JsonRpcHandler::ErrorCode::INVALID_REQUEST, responses[1].dig(:error, :code)
        end

        test "locks the modern era on a successful server/discover and rejects a later initialize with -32601" do
          responses = run_transport_session([
            { jsonrpc: "2.0", method: "server/discover", id: 1 },
            initialize_request(id: 2),
            modern_tools_list_request(id: 3),
          ])

          assert_equal Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, responses[0].dig(:result, :supportedVersions)
          assert_equal :modern, session_era
          # SEP-2575 removes `initialize` from the modern lifecycle, so a modern-locked connection
          # answers it with Method not found.
          assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, responses[1].dig(:error, :code)
          refute responses[2].key?(:error)
        end

        test "locks the modern era on a successful request carrying the modern envelope" do
          responses = run_transport_session([modern_tools_list_request(id: 1)])

          refute responses[0].key?(:error)
          assert_equal :modern, session_era
        end

        test "locks the modern era on a batch as on a single frame" do
          responses = run_transport_session([
            [{ jsonrpc: "2.0", method: "server/discover", id: 1 }, modern_tools_list_request(id: 2)],
            initialize_request(id: 3),
            { jsonrpc: "2.0", method: "tools/list", id: 4 },
          ])

          assert_equal [false, false], responses[0].map { |response| response.key?(:error) }
          assert_equal :modern, session_era
          assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, responses[1].dig(:error, :code)
          assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, responses[2].dig(:error, :code)
        end

        test "a message of a batch meets the era that the message before it locked" do
          responses = run_transport_session([
            [modern_tools_list_request(id: 1), initialize_request(id: 2), { jsonrpc: "2.0", method: "tools/list", id: 3 }],
          ])

          assert_equal(
            [nil, JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, JsonRpcHandler::ErrorCode::INVALID_PARAMS],
            responses[0].map { |response| response.dig(:error, :code) },
          )
          assert_equal :modern, session_era
        end

        test "rejects a removed lifecycle method carrying the envelope in a batch that is the connection's first frame" do
          ping = modern_tools_list_request(id: 1).merge(method: "ping")
          responses = run_transport_session([[ping], [ping.merge(id: 2), ping.merge(id: 3)]])

          assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, responses[0].dig(:error, :code)
          assert_equal [JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND] * 2, responses[1].map { |response| response.dig(:error, :code) }
          assert_nil session_era
        end

        test "rejects a removed lifecycle method carrying the envelope as the connection's first frame" do
          # The era locks only after a response succeeds, so this frame reaches the server unlocked.
          # SEP-2575 removed `resources/subscribe`, and the envelope is what identifies the request as modern.
          responses = run_transport_session([
            {
              jsonrpc: "2.0",
              method: "resources/subscribe",
              id: 1,
              params: {
                uri: "https://example.invalid/resource",
                _meta: {
                  "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                  "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                  "io.modelcontextprotocol/clientCapabilities": {},
                },
              },
            },
          ])

          assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, responses[0].dig(:error, :code)
          refute_equal :legacy, session_era
        end

        test "does not lock an era when the era-distinctive request fails" do
          # An unsupported envelope version fails with -32022, so the connection stays unlocked
          # and a legacy initialize can still succeed afterwards.
          responses = run_transport_session([
            modern_tools_list_request(id: 1, version: "2027-01-01"),
            initialize_request(id: 2),
          ])

          assert_equal ErrorCodes::UNSUPPORTED_PROTOCOL_VERSION, responses[0].dig(:error, :code)
          refute responses[1].key?(:error)
          assert_equal :legacy, session_era
        end

        test "requires the modern envelope after a modern era lock" do
          responses = run_transport_session([
            modern_tools_list_request(id: 1),
            { jsonrpc: "2.0", method: "tools/list", id: 2 },
          ])

          refute responses[0].key?(:error)
          assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, responses[1].dig(:error, :code)
        end

        test "answers removed lifecycle methods with -32601 after a modern era lock" do
          removed_requests = Methods::MODERN_REMOVED_METHODS.each_with_index.map do |method, index|
            { jsonrpc: "2.0", method: method, id: index + 2 }
          end
          responses = run_transport_session([modern_tools_list_request(id: 1)] + removed_requests)

          refute responses[0].key?(:error)
          responses[1..].each_with_index do |response, index|
            method = Methods::MODERN_REMOVED_METHODS[index]
            assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, response.dig(:error, :code), "expected -32601 for #{method}"
          end
        end

        test "subscriptions/listen is not served over stdio and answers -32601" do
          # Like the Python SDK, the stream-pair transport does not serve the SEP-2575 notification subscription stream.
          listen = {
            jsonrpc: "2.0",
            method: "subscriptions/listen",
            id: "listen-1",
            params: {
              notifications: { toolsListChanged: true },
              _meta: {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": {},
              },
            },
          }

          responses = run_transport_session([listen])

          assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, responses[0].dig(:error, :code)
        end

        test "a modern connection is sent none of the notifications that need a subscription" do
          server = @server

          @server.define_tool(name: "change") do |server_context:, **|
            server.notify_tools_list_changed
            server.notify_prompts_list_changed
            server.notify_resources_list_changed
            server_context.notify_resources_updated(uri: "file:///a")
            Tool::Response.new([{ type: "text", text: "changed" }])
          end

          meta = { "io.modelcontextprotocol/protocolVersion" => "2026-07-28", "io.modelcontextprotocol/clientCapabilities" => {} }

          # The connection is modern from its first modern request that succeeds, here `server/discover`.
          frames = [
            { jsonrpc: "2.0", id: 1, method: "server/discover", params: { _meta: meta } },
            { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "change", arguments: {}, _meta: meta } },
          ]

          lines = run_transport_session(frames)

          assert_equal([1, 2], lines.map { |line| line[:id] })
          assert_empty(lines.map { |line| line[:method] }.compact)
          assert_equal("changed", lines[1].dig(:result, :content, 0, :text))
          refute(@transport.send_notification(Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED))
          refute(@transport.send_notification(Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED.to_sym))
        end

        test "a legacy connection is sent the list changed notifications" do
          server = @server
          @server.define_tool(name: "change") do |**|
            server.notify_tools_list_changed
            server.notify_prompts_list_changed
            server.notify_resources_list_changed
            Tool::Response.new([{ type: "text", text: "changed" }])
          end
          frames = [
            { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "c", version: "1" } } },
            { jsonrpc: "2.0", method: "notifications/initialized" },
            { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "change", arguments: {} } },
          ]

          lines = run_transport_session(frames)

          assert_equal(
            ["notifications/tools/list_changed", "notifications/prompts/list_changed", "notifications/resources/list_changed"],
            lines.map { |line| line[:method] }.compact,
          )
          assert_equal([1, 2], lines.map { |line| line[:id] }.compact)
        end

        test "#send_request raises on a modern-locked session" do
          run_transport_session([modern_tools_list_request(id: 1)])

          error = assert_raises(RuntimeError) do
            @transport.send_request("roots/list")
          end
          assert_match(/modern lifecycle/, error.message)
        end

        private

        # Raising here would replace the failure of the test itself.
        def join_responder(responder)
          responder.join
        rescue StandardError
          nil
        end

        def initialize_request(id:, protocol_version: "2025-11-25")
          {
            jsonrpc: "2.0",
            method: "initialize",
            id: id,
            params: initialize_params(
              protocolVersion: protocol_version,
              clientInfo: { name: "legacy_client", version: "1.0" },
            ),
          }
        end

        # `tools/list` stands in as the era-distinctive modern request: `ping` cannot,
        # because SEP-2575 removes it from the modern lifecycle (-32601 there).
        def modern_tools_list_request(id:, version: "2026-07-28")
          {
            jsonrpc: "2.0",
            method: "tools/list",
            id: id,
            params: {
              _meta: {
                "io.modelcontextprotocol/protocolVersion": version,
                "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
                "io.modelcontextprotocol/clientCapabilities": {},
              },
            },
          }
        end

        # Feeds the frames to a fresh transport session over swapped stdio and returns the parsed responses in order.
        def run_transport_session(frames)
          input = StringIO.new(frames.map { |frame| JSON.generate(frame) }.join("\n") + "\n")
          output = StringIO.new

          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = input
            $stdout = output

            thread = Thread.new { @transport.open }
            sleep(0.1)
            @transport.close
            thread.join
          ensure
            $stdin = original_stdin
            $stdout = original_stdout
          end

          output.string.each_line.map { |line| JSON.parse(line, symbolize_names: true) }
        end

        def session_era
          @transport.instance_variable_get(:@session).era
        end
      end
    end
  end
end
