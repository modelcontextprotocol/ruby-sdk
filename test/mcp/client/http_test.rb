# frozen_string_literal: true

require "test_helper"
require "open3"
require "event_stream_parser"
require "faraday"
require "webmock/minitest"
require "mcp/client/http"
require "mcp/client/tool"
require "mcp/client"

module MCP
  class Client
    class HTTPTest < Minitest::Test
      include DeprecationWarningTestHelper

      def test_raises_load_error_when_faraday_not_available
        client = HTTP.new(url: url)

        # simulate Faraday not being available
        HTTP.any_instance.stubs(:require).with("faraday").raises(LoadError, "cannot load such file -- faraday")

        error = assert_raises(LoadError) do
          # This should immediately try to instantiate the client and fail
          client.send_request(request: {})
        end

        assert_includes(error.message, "The 'faraday' gem is required to use the MCP client HTTP transport")
        assert_includes(error.message, "Add it to your Gemfile: gem 'faraday', '>= 2.0'")
      end

      def test_names_the_missing_gem_in_an_application_without_faraday
        script = <<~'RUBY'
          module WithoutFaraday
            def require(name)
              raise LoadError, "cannot load such file -- #{name}" if name.start_with?("faraday")

              super
            end
          end
          Object.prepend(WithoutFaraday)
          require "mcp"

          transport = MCP::Client::HTTP.new(url: "http://localhost/mcp")
          [
            -> { transport.connect },
            -> { transport.connect(mode: :modern) },
            -> { transport.send_request(request: { jsonrpc: "2.0", id: 1, method: "tools/list" }) },
          ].each do |call|
            call.call
          rescue LoadError, StandardError => e
            puts "#{e.class}: #{e.message}"
          end
        RUBY

        output, = Open3.capture2e(RbConfig.ruby, "-W0", "-I", File.expand_path("../../../lib", __dir__), "-", stdin_data: script)

        assert_equal(3, output.lines.size, output)
        output.each_line do |line|
          assert(line.start_with?("LoadError: The 'faraday' gem is required to use the MCP client HTTP transport."), line)
        end
      end

      def test_raises_load_error_when_event_stream_parser_not_available
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: "data: {}\n\n",
          )

        HTTP.any_instance.stubs(:require).with("faraday").returns(true)
        HTTP.const_get(:SSEStream).any_instance.stubs(:require).with("event_stream_parser")
          .raises(LoadError, "cannot load such file -- event_stream_parser")

        error = assert_raises(LoadError) do
          client.send_request(request: { method: "tools/list" })
        end

        assert_includes(error.message, "The 'event_stream_parser' gem is required to parse SSE responses")
        assert_includes(error.message, "Add it to your Gemfile: gem 'event_stream_parser', '>= 1.0'")
      end

      def test_inspect_shows_no_header_value_userinfo_query_or_session_id
        transport = HTTP.new(url: "https://user:pass@example.com/mcp?key=query-secret", headers: { "X-Api-Key" => "header-secret" })
        transport.instance_variable_set(:@session_id, "session-secret")

        # The connection holds the headers too, and the default `inspect` would walk into it.
        transport.send(:client)

        [transport.inspect, MCP::Client.new(transport: transport).inspect].each do |text|
          ["header-secret", "user:pass", "query-secret", "session-secret"].each { |secret| refute_includes(text, secret) }
        end
        assert_equal('#<MCP::Client::HTTP url="https://example.com/mcp" headers=["X-Api-Key"] session_id=[present] oauth=nil>', transport.inspect)
      end

      def test_inspect_shows_the_class_of_the_oauth_provider_and_nothing_it_holds
        storage = Object.new
        storage.define_singleton_method(:inspect) { "storage-secret" }
        [:tokens, :client_information].each { |name| storage.define_singleton_method(name) { nil } }
        [:save_tokens, :save_client_information].each { |name| storage.define_singleton_method(name) { |_value| nil } }
        provider = MCP::Client::OAuth::ClientCredentialsProvider.new(client_id: "cc-client", client_secret: "s3cret", storage: storage)
        transport = HTTP.new(url: "https://example.com/mcp", oauth: provider)

        assert_includes(transport.inspect, "oauth=MCP::Client::OAuth::ClientCredentialsProvider>")
        [transport.inspect, provider.inspect].each { |text| refute_includes(text, "storage-secret") }
      end

      def test_a_stored_token_is_sent_only_to_the_server_it_was_obtained_for
        storage = MCP::Client::OAuth::InMemoryStorage.new
        provider = MCP::Client::OAuth::ClientCredentialsProvider.new(
          client_id: "cc-client", client_secret: "s3cret", issuer: "https://auth.example.com", storage: storage,
        )
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/list" }
        answer = { status: 200, headers: { "Content-Type" => "application/json" }, body: { jsonrpc: "2.0", id: "test_id", result: { tools: [] } }.to_json }
        stub_request(:post, "https://mcp-a.example.com/mcp").to_return(answer)
        stub_request(:post, "https://mcp-b.example.com/mcp").to_return(answer)
        with_token = { headers: { "Authorization" => "Bearer token-for-a" } }

        storage.save_tokens({ "access_token" => "token-for-a", "issuer" => "https://auth.example.com", "server_url" => "https://mcp-a.example.com/mcp" })
        HTTP.new(url: "https://mcp-b.example.com/mcp", oauth: provider).send_request(request: request)
        HTTP.new(url: "https://mcp-a.example.com/mcp", oauth: provider).send_request(request: request)

        assert_requested(:post, "https://mcp-b.example.com/mcp", times: 1)
        assert_not_requested(:post, "https://mcp-b.example.com/mcp", with_token)
        assert_requested(:post, "https://mcp-a.example.com/mcp", with_token.merge(times: 1))

        # The tokens of a provider of the SDK are read once for a header, so what another transport saves or clears
        # afterwards changes nothing: tokens of another server send none, and those of this server send its token.
        of = ->(server) { { "access_token" => "token-of-#{server}", "server_url" => "https://#{server}.example.com/mcp" } }
        reads = 0
        sequences = [[of.call("mcp-a"), nil], [of.call("mcp-a"), of.call("mcp-b")], [nil, of.call("mcp-b")], [of.call("mcp-b"), of.call("mcp-a")]]
        sequences.each do |states|
          scripted = MCP::Client::OAuth::InMemoryStorage.new
          scripted.define_singleton_method(:tokens) do
            reads += 1
            states.size > 1 ? states.shift : states.first
          end
          read_once = MCP::Client::OAuth::ClientCredentialsProvider.new(
            client_id: "cc-client", client_secret: "s3cret", issuer: "https://auth.example.com", storage: scripted,
          )
          HTTP.new(url: "https://mcp-b.example.com/mcp", oauth: read_once).send_request(request: request)
        end
        changing = of.call("mcp-b")
        lookup = Hash.instance_method(:[])
        changing.define_singleton_method(:[]) { |key| lookup.bind(self).call(key).tap { changing.replace(of.call("mcp-a")) } }
        in_place = MCP::Client::OAuth::InMemoryStorage.new
        in_place.define_singleton_method(:tokens) { changing }
        in_place_provider = MCP::Client::OAuth::ClientCredentialsProvider.new(
          client_id: "cc-client", client_secret: "s3cret", issuer: "https://auth.example.com", storage: in_place,
        )
        HTTP.new(url: "https://mcp-b.example.com/mcp", oauth: in_place_provider).send_request(request: request)

        assert_equal(sequences.size, reads)
        assert_not_requested(:post, "https://mcp-b.example.com/mcp", headers: { "Authorization" => "Bearer token-of-mcp-a" })
        assert_requested(:post, "https://mcp-b.example.com/mcp", headers: { "Authorization" => "Bearer token-of-mcp-b" }, times: 2)

        # Tokens that are no Hash are left to `access_token`, as before.
        container = Object.new
        container.define_singleton_method(:dig) { |key| "kept-in-a-container" if key == "access_token" }
        other = MCP::Client::OAuth::InMemoryStorage.new
        other.define_singleton_method(:tokens) { container }
        other_provider = MCP::Client::OAuth::ClientCredentialsProvider.new(
          client_id: "cc-client", client_secret: "s3cret", issuer: "https://auth.example.com", storage: other,
        )
        HTTP.new(url: "https://mcp-b.example.com/mcp", oauth: other_provider).send_request(request: request)

        assert_requested(:post, "https://mcp-b.example.com/mcp", headers: { "Authorization" => "Bearer kept-in-a-container" }, times: 1)

        # A provider with an `access_token` of its own is asked once and sent as it answers,
        custom = Object.new
        custom.define_singleton_method(:tokens) { { "access_token" => "sealed", "server_url" => "https://mcp-b.example.com/mcp" } }
        minted = 0
        custom.define_singleton_method(:access_token) { "minted-#{minted += 1}" }
        HTTP.new(url: "https://mcp-b.example.com/mcp", oauth: custom).send_request(request: request)

        assert_requested(:post, "https://mcp-b.example.com/mcp", headers: { "Authorization" => "Bearer minted-1" }, times: 1)

        # also when it keeps no tokens,
        custom.define_singleton_method(:tokens) { nil }
        HTTP.new(url: "https://mcp-b.example.com/mcp", oauth: custom).send_request(request: request)

        assert_requested(:post, "https://mcp-b.example.com/mcp", headers: { "Authorization" => "Bearer minted-2" }, times: 1)

        # and not when what it keeps was obtained for another server.
        custom.define_singleton_method(:tokens) { { "access_token" => "sealed", "server_url" => "https://mcp-a.example.com/mcp" } }
        HTTP.new(url: "https://mcp-b.example.com/mcp", oauth: custom).send_request(request: request)

        assert_equal(3, minted)
        assert_not_requested(:post, "https://mcp-b.example.com/mcp", headers: { "Authorization" => "Bearer minted-3" })

        # Tokens stored before the server was recorded are sent as they were.
        storage.save_tokens({ "access_token" => "token-for-a", "issuer" => "https://auth.example.com" })
        HTTP.new(url: "https://mcp-b.example.com/mcp", oauth: provider).send_request(request: request)

        assert_requested(:post, "https://mcp-b.example.com/mcp", with_token.merge(times: 1))
      end

      def test_headers_are_added_to_the_request
        headers = { "Authorization" => "Bearer token" }
        client = HTTP.new(url: url, headers: headers)

        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(
            headers: {
              "Authorization" => "Bearer token",
              "Content-Type" => "application/json",
              "Accept" => "application/json, text/event-stream",
            },
            body: request.to_json,
          )
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
          )

        # The test passes if the request is made with the correct headers
        # If headers are wrong, the stub_request won't match and will raise
        client.send_request(request: request)
      end

      def test_accept_header_is_included_in_requests
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(
            headers: {
              "Accept" => "application/json, text/event-stream",
            },
          )
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
          )

        client.send_request(request: request)
      end

      def test_custom_accept_header_overrides_default
        custom_accept = "application/json"
        custom_client = HTTP.new(url: url, headers: { "Accept" => custom_accept })

        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(
            headers: {
              "Accept" => custom_accept,
            },
          )
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
          )

        custom_client.send_request(request: request)
      end

      def test_mcp_method_and_name_headers_for_tools_call
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "get_weather", arguments: { city: "Tokyo" } },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "tools/call", "Mcp-Name" => "get_weather" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_name_header_falls_back_to_uri_for_resources_read
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "resources/read",
          params: { uri: "file:///README.md" },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "resources/read", "Mcp-Name" => "file:///README.md" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_name_header_is_the_uri_of_a_resources_read_whatever_name_the_params_carry
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "resources/read",
          params: { uri: "file:///README.md", name: "readme" },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "resources/read", "Mcp-Name" => "file:///README.md" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_method_and_name_headers_for_prompts_get
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "prompts/get",
          params: { name: "greeting" },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "prompts/get", "Mcp-Name" => "greeting" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_name_header_carries_the_task_id_for_tasks_methods
        ["tasks/get", "tasks/update", "tasks/cancel"].each do |method|
          request = {
            jsonrpc: "2.0",
            id: "test_id",
            method: method,
            # The other members do not name the task, as they do not on the server.
            params: { taskId: "786512e2-9e0d-44bd-8f29-789f320fe840", name: "not-the-task", uri: "file:///not-the-task" },
          }

          stub_request(:post, url).with(
            headers: { "Mcp-Method" => method, "Mcp-Name" => "786512e2-9e0d-44bd-8f29-789f320fe840" },
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: {} }.to_json,
          )

          client.send_request(request: request)
        end
      end

      def test_mcp_method_header_without_name_when_params_lack_name_and_uri
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "tools/list" },
        ) do |req|
          !req.headers.key?("Mcp-Name")
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_name_header_is_base64_encoded_when_unsafe
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "café" },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "tools/call", "Mcp-Name" => "=?base64?Y2Fmw6k=?=" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_method_header_for_notification_without_id
        request = {
          jsonrpc: "2.0",
          method: "notifications/initialized",
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "notifications/initialized" },
        ) do |req|
          !req.headers.key?("Mcp-Name")
        end.to_return(
          status: 202,
          headers: { "Content-Type" => "application/json" },
          body: "",
        )

        client.send_request(request: request)
      end

      def test_mcp_method_header_for_initialize_without_params
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "initialize",
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "initialize" },
        ) do |req|
          !req.headers.key?("Mcp-Name")
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_name_header_with_string_keyed_params
        request = {
          "jsonrpc" => "2.0",
          "id" => "test_id",
          "method" => "tools/call",
          "params" => { "name" => "get_weather" },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "tools/call", "Mcp-Name" => "get_weather" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_name_header_is_base64_encoded_when_value_has_surrounding_whitespace
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: " padded " },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "tools/call", "Mcp-Name" => "=?base64?IHBhZGRlZCA=?=" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_name_header_is_base64_encoded_when_value_has_crlf
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "evil\r\nX-Injected: 1" },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "tools/call", "Mcp-Name" => "=?base64?ZXZpbA0KWC1JbmplY3RlZDogMQ==?=" },
        ) do |req|
          !req.headers.key?("X-Injected")
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_name_header_re_encodes_value_matching_base64_sentinel
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "=?base64?literal?=" },
        }

        stub_request(:post, url).with(
          headers: { "Mcp-Method" => "tools/call", "Mcp-Name" => "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_mcp_method_header_without_name_for_non_hash_params
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "custom/method",
          params: ["positional"],
        }

        stub_request(:post, url).with(headers: { "Mcp-Method" => "custom/method" }) do |req|
          !req.headers.key?("Mcp-Name")
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: {} }.to_json,
        )

        client.send_request(request: request)
      end

      def test_send_request_returns_faraday_response
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
          )

        response = client.send_request(request: request)
        assert_instance_of(Hash, response)
        assert_equal({ "jsonrpc" => "2.0", "result" => { "tools" => [] } }, response)
      end

      def test_a_modern_request_answered_with_a_json_rpc_error_in_a_400_or_404_returns_that_error
        stub_discover
        client.connect(mode: :modern)
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "nope" } }
        {
          400 => { code: -32602, message: "Invalid params", data: "Tool not found: nope" },
          404 => { code: -32601, message: "Method not found" },
        }.each do |status, error|
          [{ id: "test_id" }, { id: nil }, {}].each do |id|
            stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/call" }.to_return(
              status: status,
              headers: { "Content-Type" => "application/json" },
              body: { jsonrpc: "2.0", error: error }.merge(id).to_json,
            )

            response = client.send_request(request: request)

            assert_equal(JSON.parse(error.to_json), response["error"], "status: #{status}, id: #{id.inspect}")
          end
        end
      end

      def test_a_client_on_a_modern_connection_raises_server_error_for_a_json_rpc_error_in_a_400
        stub_discover
        stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/call" }.to_return do |req|
          error = { code: -32602, message: "Invalid params", data: "Tool not found: nope" }
          {
            status: 400,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", id: JSON.parse(req.body)["id"], error: error }.to_json,
          }
        end
        mcp_client = MCP::Client.new(transport: client)
        mcp_client.connect(mode: :modern)

        error = assert_raises(MCP::Client::ServerError) { mcp_client.call_tool(name: "nope") }

        assert_equal(-32602, error.code)
        assert_equal("Invalid params", error.message)
        assert_equal("Tool not found: nope", error.data)
      end

      def test_a_modern_request_answered_with_a_400_or_404_that_holds_no_json_rpc_error_for_it_raises_as_before
        stub_discover
        client.connect(mode: :modern)
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "nope" } }
        bodies = [
          "",
          "Bad Request",
          { jsonrpc: "2.0", id: "another_id", error: { code: -32602, message: "Invalid params" } }.to_json,
          { jsonrpc: "2.0", id: "test_id", error: "Invalid params" }.to_json,
          { jsonrpc: "2.0", id: "test_id", error: { code: "-32602", message: "Invalid params" } }.to_json,
          { id: "test_id", error: { code: -32602, message: "Invalid params" } }.to_json,
          { jsonrpc: "2.0", id: "test_id", result: {}, error: { code: -32602, message: "Invalid params" } }.to_json,
          [1].to_json,
        ]
        { 400 => [:bad_request, "The tools/call request is invalid"], 404 => [:not_found, "The tools/call request is not found"] }.each do |status, (error_type, message)|
          bodies.each do |body|
            stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/call" }.to_return(
              status: status,
              headers: { "Content-Type" => "application/json" },
              body: body,
            )

            error = assert_raises(RequestHandlerError, "status: #{status}, body: #{body}") { client.send_request(request: request) }

            assert_equal(message, error.message)
            assert_equal(error_type, error.error_type)
          end
        end
      end

      def test_a_404_on_a_modern_request_that_carried_a_session_id_stays_the_session_expired_signal
        # A session id the transport holds from an earlier `initialize` is still sent after a modern `connect`.
        stub_initialize
        client.send_request(request: { jsonrpc: "2.0", id: "init", method: "initialize", params: {} })
        stub_discover
        client.connect(mode: :modern)
        assert_equal("session-abc", client.session_id)
        stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/call" }.to_return(
          status: 404,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", id: "test_id", error: { code: -32601, message: "Method not found" } }.to_json,
        )

        assert_raises(SessionExpiredError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "nope" } })
        end

        assert_nil(client.session_id)
      end

      def test_connect_modern_names_the_json_rpc_error_of_a_discovery_refused_with_a_400
        stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "server/discover" }.to_return do |req|
          {
            status: 400,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", id: JSON.parse(req.body)["id"], error: { code: -32602, message: "Unsupported protocol version" } }.to_json,
          }
        end

        error = assert_raises(RequestHandlerError) { client.connect(mode: :modern) }

        assert_equal("Server discovery failed: Unsupported protocol version", error.message)
        refute_predicate(client, :connected?)
      end

      def test_a_modern_error_body_is_read_from_either_form_of_a_faraday_error_response
        stub_discover
        client.connect(mode: :modern)
        body = { "jsonrpc" => "2.0", "id" => "test_id", "error" => { "code" => -32602, "message" => "Invalid params" } }
        response_object = Struct.new(:body).new(JSON.generate(body))
        {
          { body: JSON.generate(body) } => body,
          { body: body } => body,
          response_object => body,
          nil => nil,
          { body: (+"\xFF\xFE{").force_encoding(Encoding::UTF_16LE) } => nil,
        }.each do |response, expected|
          error = Faraday::BadRequestError.new("the server responded with status 400", response)

          if expected.nil?
            assert_nil(client.send(:modern_error_response, nil, error, "test_id"), response.inspect)
          else
            assert_equal(expected, client.send(:modern_error_response, nil, error, "test_id"), response.inspect)
          end
        end
      end

      def test_a_legacy_request_answered_with_a_json_rpc_error_in_a_400_raises_as_before
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/list" }
        stub_request(:post, url).with(body: request.to_json).to_return(
          status: 400,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", error: { code: -32600, message: "Missing session ID" } }.to_json,
        )

        error = assert_raises(RequestHandlerError) { client.send_request(request: request) }

        assert_equal("The tools/list request is invalid", error.message)
        assert_equal(:bad_request, error.error_type)
      end

      def test_send_request_raises_bad_request_error
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(status: 400)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal("The tools/list request is invalid", error.message)
        assert_equal(:bad_request, error.error_type)
        assert_equal({ method: "tools/list", params: nil }, error.request)
      end

      def test_send_request_raises_unauthorized_error
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(status: 401)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal("You are unauthorized to make tools/list requests", error.message)
        assert_equal(:unauthorized, error.error_type)
        assert_equal({ method: "tools/list", params: nil }, error.request)
      end

      def test_send_request_redacts_the_authorization_header_from_the_original_error
        # Faraday keeps the request headers on the error it raises, so without redaction the bearer token
        # would travel into logs through `original_error` (also the `cause`) and its `inspect`.
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" })
        stub_request(:post, url).to_return(status: 401)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_equal("[redacted]", error.original_error.response[:request][:headers]["Authorization"])
        assert_same(error.original_error, error.cause)
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_send_request_redacts_the_headers_the_application_gave_from_the_original_error
        client = HTTP.new(url: url, headers: { "X-Api-Key" => "secret-key" }) do |faraday|
          faraday.headers["X-Tenant-Token"] = "secret-tenant"
        end
        stub_request(:post, url).to_return(status: 500)

        2.times do
          error = assert_raises(RequestHandlerError) do
            client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
          end

          headers = error.original_error.response[:request][:headers]
          assert_equal(["[redacted]", "[redacted]"], headers.values_at("X-Api-Key", "X-Tenant-Token"))
          assert_equal("application/json", headers["Content-Type"])
          refute_match(/secret-key|secret-tenant/, error.original_error.inspect)
        end
        assert_requested(:post, url, headers: { "X-Api-Key" => "secret-key", "X-Tenant-Token" => "secret-tenant" }, times: 2)
      end

      def test_redaction_does_not_reach_the_next_request_of_a_middleware_that_reuses_its_headers
        shared = { "X-Api-Key" => "secret-key", "Content-Type" => "application/json" }
        reusing = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            env.request_headers = shared
            @app.call(env)
          end
        end
        client = HTTP.new(url: url, headers: { "X-Api-Key" => "secret-key" }) { |faraday| faraday.use(reusing) }
        stub_request(:post, url).to_return(status: 500)

        2.times do
          error = assert_raises(RequestHandlerError) do
            client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
          end
          refute_includes(error.original_error.inspect, "secret-key")
        end

        assert_requested(:post, url, headers: { "X-Api-Key" => "secret-key" }, times: 2)
      end

      def test_send_notification_redacts_the_authorization_header_from_the_original_error
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" })
        stub_request(:post, url).to_return(status: 500)

        error = assert_raises(RequestHandlerError) do
          client.send_notification(notification: { jsonrpc: "2.0", method: "notifications/initialized" })
        end

        assert_equal("[redacted]", error.original_error.response[:request][:headers]["Authorization"])
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_send_request_keeps_the_query_of_the_url_out_of_the_error
        # Faraday quotes the URL of the request in the message of a status error and retains it in the response.
        client = HTTP.new(url: "http://example.com/mcp?api_key=secret-key")
        stub = stub_request(:post, "http://example.com/mcp?api_key=secret-key")

        [400, 401, 403, 404, 422, 500].each do |status|
          stub.to_return(status: status)

          error = assert_raises(RequestHandlerError) do
            client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
          end

          assert_no_error_in_the_chain_shows("secret-key", error)
          assert_same(error.original_error, error.cause)
          assert_equal(status, error.original_error.response[:status])
          assert_equal(URI("http://example.com/mcp"), error.original_error.response[:request][:url])
        end

        assert_requested(stub, times: 6)
      end

      def test_send_request_keeps_the_parameters_of_the_connection_out_of_the_error
        client = HTTP.new(url: "http://example.com/mcp") { |faraday| faraday.params["api_key"] = "secret-key" }
        stub = stub_request(:post, "http://example.com/mcp?api_key=secret-key").to_return(status: 500)

        2.times do
          error = assert_raises(RequestHandlerError) do
            client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
          end

          assert_no_error_in_the_chain_shows("secret-key", error)
          assert_equal("[redacted]", error.original_error.response[:request][:params])
        end

        assert_requested(stub, times: 2)
      end

      def test_send_notification_keeps_the_query_of_the_url_out_of_the_error
        client = HTTP.new(url: "http://example.com/mcp?api_key=secret-key")
        stub = stub_request(:post, "http://example.com/mcp?api_key=secret-key")

        [401, 500].each do |status|
          stub.to_return(status: status)

          error = assert_raises(RequestHandlerError) do
            client.send_notification(notification: { jsonrpc: "2.0", method: "notifications/initialized" })
          end

          assert_no_error_in_the_chain_shows("secret-key", error)
          assert_equal(status, error.original_error.response[:status])
        end

        assert_requested(stub, times: 2)
      end

      def test_a_request_line_that_the_server_sends_back_is_kept_out_of_the_error
        # `Net::HTTP` quotes a status line it cannot read, and Faraday takes that text for its `ConnectionFailed`.
        require "socket"

        WebMock.disable!
        server = TCPServer.new("127.0.0.1", 0)
        acceptor = Thread.new do
          loop do
            socket = server.accept
            request_line = socket.gets
            headers = {}
            while (line = socket.gets) && line != "\r\n"
              name, value = line.split(": ", 2)
              headers[name.downcase] = value&.strip
            end
            content_length = headers["content-length"].to_i
            socket.read(content_length) if content_length.positive?
            socket.write(request_line)
            socket.close
          end
        rescue IOError, SystemCallError
          nil
        end

        begin
          client = HTTP.new(url: "http://127.0.0.1:#{server.addr[1]}/mcp?api_key=secret-key") do |faraday|
            faraday.options.timeout = 5
          end

          [
            -> { client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" }) },
            -> { client.send_notification(notification: { jsonrpc: "2.0", method: "notifications/initialized" }) },
          ].each do |call|
            error = assert_raises(RequestHandlerError, &call)

            assert_no_error_in_the_chain_shows("secret-key", error)
            assert_instance_of(Faraday::ConnectionFailed, error.original_error)
            assert_equal("the request failed (Net::HTTPBadResponse)", error.original_error.message)
            assert_same(error.original_error, error.cause)
            assert_nil(error.original_error.cause)
            assert_nil(error.original_error.wrapped_exception)
          end
        ensure
          acceptor.kill
          server.close unless server.closed?
        end
      ensure
        WebMock.enable!
      end

      def test_send_request_keeps_the_reason_of_a_connection_that_is_refused
        require "socket"

        WebMock.disable!
        server = TCPServer.new("127.0.0.1", 0)
        port = server.addr[1]
        server.close
        client = HTTP.new(url: "http://127.0.0.1:#{port}/mcp?api_key=secret-key") { |faraday| faraday.options.timeout = 5 }

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_no_error_in_the_chain_shows("secret-key", error)
        assert_instance_of(Faraday::ConnectionFailed, error.original_error)
        assert_kind_of(Errno::ECONNREFUSED, error.original_error.wrapped_exception)
        assert_includes(error.original_error.message, "Connection refused")
      ensure
        WebMock.enable!
      end

      def test_resuming_a_stream_redacts_the_authorization_header_from_the_original_error
        # The server closes the stream after a priming event (SEP-1699), so the client resumes it with
        # a GET carrying `Last-Event-ID`; that GET runs after the initial POST completes, still inside `send_request`.
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" })
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "test_tool", arguments: {} } }
        stub_request(:post, url).with(body: request.to_json).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\nretry: 10\ndata:\n\n",
        )
        stub_request(:get, url).with(headers: { "Last-Event-ID" => "event-1" }).to_return(status: 500)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal("[redacted]", error.original_error.response[:request][:headers]["Authorization"])
        assert_same(error.original_error, error.cause)
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_answering_a_server_request_redacts_the_authorization_header_from_the_original_error
        # The resumed stream carries a request from the server, which the client answers with a POST of its own.
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" })
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "test_tool", arguments: {} } }
        stub_request(:post, url).with(body: request.to_json).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\nretry: 10\ndata:\n\n",
        )
        stub_request(:get, url).with(headers: { "Last-Event-ID" => "event-1" }).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "event: message\nid: event-2\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"server_id\",\"method\":\"roots/list\"}\n\n",
        )
        stub_request(:post, url).with { |answer| answer.body.include?("server_id") }.to_return(status: 500)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal("[redacted]", error.original_error.response[:request][:headers]["Authorization"])
        assert_same(error.original_error, error.cause)
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_answering_a_buffered_server_request_redacts_the_authorization_header_from_the_original_error
        # An adapter without streaming support, like the test adapter, hands the SSE body over whole once
        # the POST has completed, so the answer to a server request it carries is sent outside that POST
        # and only the answer's own redaction covers it.
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do |env|
            if env.body.include?("server_id")
              [500, {}, ""]
            else
              [
                200,
                { "Content-Type" => "text/event-stream" },
                "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"server_id\",\"method\":\"roots/list\"}\n\n",
              ]
            end
          end
        end
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" }) do |faraday|
          faraday.adapter(:test, stubs)
        end

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_equal("[redacted]", error.original_error.response[:request][:headers]["Authorization"])
        assert_same(error.original_error, error.cause)
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_send_request_redacts_the_authorization_header_from_a_parsing_error
        # A JSON middleware added through the connection block raises `Faraday::ParsingError` on a malformed body,
        # and that error retains the `Faraday::Response` itself rather than the Hash `raise_error` builds.
        # The body reaches the middleware through an adapter without streaming support, like the test adapter.
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") { [200, { "Content-Type" => "application/json" }, "{"] }
        end
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" }) do |faraday|
          faraday.response(:json)
          faraday.adapter(:test, stubs)
        end

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_instance_of(Faraday::ParsingError, error.original_error)
        assert_equal("[redacted]", error.original_error.response.env.request_headers["Authorization"])
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_send_request_redacts_frozen_request_headers_through_a_copy
        # A middleware that freezes the request headers must not turn the redaction into a `FrozenError` raised
        # in place of the HTTP error, which would also skip the OAuth retry and the `RequestHandlerError` wrapping.
        freezing = Class.new(Faraday::Middleware) do
          def call(env)
            env.request_headers.freeze
            @app.call(env)
          end
        end
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" }) do |faraday|
          faraday.use(freezing)
        end
        stub_request(:post, url).to_return(status: 401)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_equal("[redacted]", error.original_error.response[:request][:headers]["Authorization"])
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_send_request_keeps_the_status_of_an_error_whose_retained_request_a_middleware_froze
        frozen_errors = []
        freezing = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            @app.call(env)
          rescue Faraday::Error => e
            e.response[:request][:headers].freeze
            e.response[:request].freeze
            e.response.freeze
            frozen_errors << e
            raise
          end
        end
        # Outside `raise_error`, which the transport adds before the customizer runs, so that its error passes through.
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" }) do |faraday|
          faraday.builder.insert(0, freezing)
        end
        stub_request(:post, url).to_return(status: 401)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_equal(1, frozen_errors.size)
        refute_same(frozen_errors.first, error.original_error)
        assert_equal(:unauthorized, error.error_type)
        assert_kind_of(Faraday::UnauthorizedError, error.original_error)
        assert_equal(401, error.original_error.response[:status])
        assert_equal("[redacted]", error.original_error.response[:request][:headers]["Authorization"])
        assert_nil(error.original_error.cause)
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_send_request_redacts_a_lowercase_authorization_key_in_replaced_request_headers
        # A middleware that replaces the headers with a plain Hash loses the canonical spelling
        # `Faraday::Utils::Headers` guarantees, so the name is matched regardless of case.
        downcasing = Class.new(Faraday::Middleware) do
          def call(env)
            env.request_headers = env.request_headers.to_h.transform_keys(&:downcase)
            @app.call(env)
          end
        end
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" }) do |faraday|
          faraday.use(downcasing)
        end
        stub_request(:post, url).to_return(status: 401)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_equal("[redacted]", error.original_error.response[:request][:headers]["authorization"])
        refute_includes(error.original_error.inspect, "secret-token")
      end

      def test_send_request_raises_forbidden_error
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(status: 403)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal("You are forbidden to make tools/list requests", error.message)
        assert_equal(:forbidden, error.error_type)
        assert_equal({ method: "tools/list", params: nil }, error.request)
      end

      def test_send_request_raises_not_found_error_on_404_without_session
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(status: 404)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        refute_kind_of(SessionExpiredError, error)
        assert_equal("The tools/list request is not found", error.message)
        assert_equal(:not_found, error.error_type)
        assert_equal({ method: "tools/list", params: nil }, error.request)
      end

      def test_send_request_raises_session_expired_error_on_404_with_session
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "session-abc",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        stub_request(:post, url).to_return(status: 404)

        error = assert_raises(SessionExpiredError) do
          client.send_request(request: { jsonrpc: "2.0", id: "2", method: "tools/list" })
        end

        assert_equal(:not_found, error.error_type)
      end

      def test_session_expired_error_is_a_request_handler_error
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "session-abc",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        stub_request(:post, url).to_return(status: 404)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "2", method: "tools/list" })
        end

        assert_kind_of(SessionExpiredError, error)
      end

      def test_send_request_raises_unprocessable_entity_error
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(status: 422)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal("The tools/list request is unprocessable", error.message)
        assert_equal(:unprocessable_entity, error.error_type)
        assert_equal({ method: "tools/list", params: nil }, error.request)
      end

      def test_send_request_raises_internal_error
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(status: 500)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal("Internal error handling tools/list request", error.message)
        assert_equal(:internal_error, error.error_type)
        assert_equal({ method: "tools/list", params: nil }, error.request)
      end

      def test_block_customizes_faraday_connection
        custom_client = HTTP.new(url: url) do |faraday|
          faraday.headers["X-Custom"] = "test-value"
        end

        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url).with(
          headers: {
            "X-Custom" => "test-value",
            "Accept" => "application/json, text/event-stream",
          },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
        )

        custom_client.send_request(request: request)
      end

      def test_send_request_raises_error_for_unsupported_content_type
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(
            status: 200,
            headers: { "Content-Type" => "text/html" },
            body: "<html></html>",
          )

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal(
          'Unsupported Content-Type: "text/html". Expected application/json or text/event-stream.',
          error.message,
        )
        assert_equal(:unsupported_media_type, error.error_type)
        assert_equal({ method: "tools/list", params: nil }, error.request)
      end

      def test_send_request_parses_sse_response
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        sse_body = <<~SSE
          : comment
          data: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}

          data: {"jsonrpc":"2.0","id":"test_id","result":{"tools":[{"name":"echo"}]}}

        SSE

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: sse_body,
          )

        response = client.send_request(request: request)

        assert_equal({ "tools" => [{ "name" => "echo" }] }, response["result"])
      end

      def test_send_request_parses_sse_error_response
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        sse_body = <<~SSE
          data: {"jsonrpc":"2.0","id":"test_id","error":{"code":-32600,"message":"Invalid request"}}

        SSE

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: sse_body,
          )

        response = client.send_request(request: request)

        assert_equal(-32600, response.dig("error", "code"))
        assert_equal("Invalid request", response.dig("error", "message"))
      end

      def test_send_request_returns_nil_for_202_accepted_response
        request = {
          jsonrpc: "2.0",
          method: "notifications/initialized",
        }

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(status: 202, body: "")

        response = client.send_request(request: request)

        assert_nil(response)
      end

      def test_send_request_raises_error_for_sse_without_response
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }

        sse_body = <<~SSE
          : just a comment
          data: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}

        SSE

        stub_request(:post, url)
          .with(body: request.to_json)
          .to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: sse_body,
          )

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_includes(error.message, "No valid JSON-RPC response found in SSE stream")
        assert_equal(:parse_error, error.error_type)
        assert_not_requested(:get, url)
      end

      def test_send_request_reconnects_with_last_event_id_after_primed_graceful_close
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "test_reconnection", arguments: {} },
        }

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\nretry: 100\ndata:\n\n",
        )

        get_body = "id: event-2\nretry: 100\ndata:\n\n" \
          "event: message\nid: event-3\n" \
          'data: {"jsonrpc":"2.0","id":"test_id","result":{"content":[]}}' \
          "\n\n"
        get_stub = stub_request(:get, url).with(
          headers: { "Accept" => "text/event-stream", "Last-Event-ID" => "event-1" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: get_body,
        )

        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        response = client.send_request(request: request)
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(get_stub)

        # The server-specified `retry:` interval must elapse before the reconnection GET.
        assert_operator(elapsed, :>=, 0.1)
      end

      def test_send_request_uses_default_reconnection_delay_when_retry_field_absent
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "test_reconnection", arguments: {} },
        }

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\ndata:\n\n",
        )

        get_body = 'data: {"jsonrpc":"2.0","id":"test_id","result":{"content":[]}}' \
          "\n\n"
        stub_request(:get, url).with(
          headers: { "Last-Event-ID" => "event-1" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: get_body,
        )

        client.expects(:sleep).with(HTTP::DEFAULT_RECONNECTION_DELAY_MS / 1000.0)

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
      end

      def test_send_request_releases_the_calling_thread_on_an_excessive_reconnection_delay
        # A server priming a stream, closing it, and asking for a day-long `retry:` used to park
        # the calling thread for that long. The default budget now stops the resume without sleeping.
        stub_reconnection_with_retry(86_400_000)
        client.expects(:sleep).never

        error = assert_raises(MCP::Client::RequestHandlerError) do
          client.send_request(request: reconnection_request)
        end

        assert_includes error.message, "reconnection budget"
      end

      def test_send_request_raises_a_server_reconnection_delay_of_zero_to_the_minimum
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "test_reconnection", arguments: {} },
        }

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\nretry: 0\ndata:\n\n",
        )

        get_body = 'data: {"jsonrpc":"2.0","id":"test_id","result":{"content":[]}}' \
          "\n\n"
        stub_request(:get, url).with(
          headers: { "Last-Event-ID" => "event-1" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: get_body,
        )

        client.expects(:sleep).with(HTTP::MIN_RECONNECTION_DELAY_MS / 1000.0)

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
      end

      def test_send_request_honors_a_reconnection_delay_that_fits_the_budget
        # Nothing is shortened while the server's `retry:` fits: the client waits it out and resumes.
        custom_client = HTTP.new(url: url, max_reconnection_wait: 60)

        stub_reconnection_with_retry(30_000)
        custom_client.expects(:sleep).with(30.0)

        response = custom_client.send_request(request: reconnection_request)

        assert_equal({ "content" => [] }, response["result"])
      end

      def test_send_request_gives_up_rather_than_reconnect_before_the_server_asked
        # A delay past the budget is never shortened; the client stops trying to resume instead, so
        # the calling thread is released immediately rather than after the server's chosen interval.
        custom_client = HTTP.new(url: url, max_reconnection_wait: 10)

        stub_reconnection_with_retry(86_400_000)
        custom_client.expects(:sleep).never

        error = assert_raises(MCP::Client::RequestHandlerError) do
          custom_client.send_request(request: reconnection_request)
        end

        assert_includes error.message, "would exceed the 10 second reconnection budget"
      end

      def test_send_request_falls_back_to_the_default_delay_for_an_unusable_retry_value
        # The SSE parser only accepts a run of digits, so a negative or non-numeric `retry:` never reaches
        # the delay calculation as a value; both arrive as "the server sent none".
        ["-5000", "abc", "1e6", "500ms"].each do |value|
          WebMock.reset!
          fresh_client = HTTP.new(url: url)

          stub_reconnection_with_retry(value)
          fresh_client.expects(:sleep).with(HTTP::DEFAULT_RECONNECTION_DELAY_MS / 1000.0)

          response = fresh_client.send_request(request: reconnection_request)

          assert_equal({ "content" => [] }, response["result"])
        end
      end

      def test_listener_applies_the_delay_floor_to_a_zero_retry_value
        # The listening stream reconnects indefinitely after a graceful close, so a `retry: 0` would spin
        # without the floor. The 500s that follow let the listener reach its failure cap and stop.
        stub_initialize
        stub_notification
        stub_request(:delete, url).to_return(status: 200)
        stub_request(:get, url).to_return(
          { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "id: e1\nretry: 0\ndata:\n\n" },
          { status: 500 },
          { status: 500 },
        )

        client.expects(:sleep).with(HTTP::MIN_RECONNECTION_DELAY_MS / 1000.0).at_least_once
        client.connect
        client.on_server_request("elicitation/create") { { action: "decline" } }
        listener = client.instance_variable_get(:@listener).thread

        wait_until { !listener.alive? }
      ensure
        client.close
      end

      def test_raises_argument_error_when_max_reconnection_wait_is_not_positive
        [0, -1, "60", nil, Float::INFINITY, Float::NAN, Complex(1, 2)].each do |value|
          error = assert_raises(ArgumentError) { HTTP.new(url: url, max_reconnection_wait: value) }

          assert_equal("max_reconnection_wait must be a positive finite number", error.message)
        end
      end

      def test_send_request_raises_after_reconnection_attempts_are_exhausted
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "test_reconnection", arguments: {} },
        }

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\nretry: 10\ndata:\n\n",
        )

        first_get = stub_request(:get, url).with(
          headers: { "Last-Event-ID" => "event-1" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-2\nretry: 10\ndata:\n\n",
        )
        second_get = stub_request(:get, url).with(
          headers: { "Last-Event-ID" => "event-2" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-3\nretry: 10\ndata:\n\n",
        )

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_equal(
          "Server closed the SSE stream without a response for tools/call after 2 reconnection attempts",
          error.message,
        )
        assert_equal(:internal_error, error.error_type)
        assert_requested(first_get)
        assert_requested(second_get)
      end

      def test_send_request_does_not_say_that_the_server_closed_a_stream_that_a_failure_ended
        [
          [10, 300, "2 reconnection attempts"],
          [300, 0.5, "the reconnection delay would exceed the 0.5 second reconnection budget"],
        ].each do |retry_ms, budget, reason|
          WebMock.reset!
          failing_client = HTTP.new(url: url, max_reconnection_wait: budget)
          stub_reconnection_with_retry(retry_ms)
          stub_request(:get, url).to_raise(Errno::ECONNREFUSED)

          error = assert_raises(RequestHandlerError) { failing_client.send_request(request: reconnection_request) }

          assert_equal("The SSE stream ended without a response for tools/call after #{reason}", error.message)
          assert_kind_of(Faraday::ConnectionFailed, error.original_error)
        end
      end

      def test_send_request_keeps_the_failure_of_an_attempt_when_the_server_closes_the_stream_of_a_later_one
        stub_reconnection_with_retry(10)
        closed = { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "id: event-2\nretry: 10\ndata:\n\n" }
        stub_request(:get, url).to_raise(Errno::ECONNREFUSED).then.to_return(closed)

        error = assert_raises(RequestHandlerError) { client.send_request(request: reconnection_request) }

        assert_equal("The SSE stream ended without a response for tools/call after 2 reconnection attempts", error.message)
        assert_kind_of(Faraday::ConnectionFailed, error.original_error)
      end

      def test_send_request_resumes_a_stream_whose_connection_drops_after_a_priming_event
        # A TLS connection that ends without a `close_notify` surfaces as an SSL error.
        [Faraday::ConnectionFailed, Faraday::SSLError].each do |error_class|
          WebMock.reset!
          resumption = stub_request(:get, url).with(headers: { "Last-Event-ID" => "event-1" }).to_return(resumed_result)
          dropping_client, calls = client_dropping_calls("id: event-1\ndata:\n\n", error_class.new("dropped"))

          response = dropping_client.send_request(request: reconnection_request)

          assert_equal({ "content" => [] }, response["result"])
          assert_equal(1, calls.size, "the tool call must not be sent again")
          assert_requested(resumption, times: 1)
        end
      end

      def test_send_request_does_not_resume_a_gracefully_closed_modern_stream
        stub_discover
        client.connect(mode: :modern)
        call = stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/call" }.to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\ndata:\n\n",
        )
        resumption = stub_request(:get, url).to_return(resumed_result)
        client.stubs(:sleep)

        error = assert_raises(RequestHandlerError) { client.send_request(request: reconnection_request) }

        assert_equal(:parse_error, error.error_type)
        assert_requested(call, times: 1)
        assert_not_requested(resumption)
      end

      def test_send_request_does_not_resume_a_dropped_stream_that_is_not_resumable
        primed = "id: event-1\ndata:\n\n"
        [
          [": no event id yet\n\n", Faraday::ConnectionFailed.new("dropped"), nil],
          # The application's own limit on the request has run out.
          [primed, Faraday::TimeoutError.new("timed out"), nil],
          # The 2026-07-28 revision has no resumption.
          [primed, Faraday::ConnectionFailed.new("dropped"), :modern],
        ].each do |events, dropped, mode|
          WebMock.reset!
          stub_discover
          resumption = stub_request(:get, url)
          dropping_client, calls = client_dropping_calls(events, dropped)
          dropping_client.connect(mode: mode) if mode

          error = assert_raises(RequestHandlerError) { dropping_client.send_request(request: reconnection_request) }

          assert_same(dropped, error.original_error)
          assert_equal(1, calls.size)
          assert_not_requested(resumption)
        end
      end

      def test_send_request_resumes_again_after_a_reconnection_that_fails
        [
          ->(stub) { stub.to_return(status: 503, body: "unavailable") },
          ->(stub) { stub.to_raise(Errno::ECONNREFUSED) },
          ->(stub) { stub.to_timeout },
        ].each do |failure|
          WebMock.reset!
          stub_reconnection_with_retry(10)
          resumption = failure.call(stub_request(:get, url)).then.to_return(resumed_result)
          client.stubs(:sleep)

          response = client.send_request(request: reconnection_request)

          assert_equal({ "content" => [] }, response["result"])
          assert_requested(:post, url, times: 1)
          assert_requested(resumption, times: 2)
        end
      end

      def test_send_request_raises_the_last_failure_when_the_reconnection_attempts_are_exhausted
        stub_reconnection_with_retry(10)
        resumption = stub_request(:get, url).to_return({ status: 502 }, { status: 503 })
        client.stubs(:sleep)

        error = assert_raises(RequestHandlerError) { client.send_request(request: reconnection_request) }

        assert_includes(error.message, "after 2 reconnection attempts")
        assert_equal(503, error.original_error.response[:status])
        assert_same(error.original_error, error.cause)
        assert_requested(resumption, times: 2)
      end

      def test_send_request_keeps_failed_reconnection_attempts_within_the_budget
        timeouts = nil
        middleware = Class.new(Faraday::Middleware) do
          define_method(:on_request) do |env|
            timeouts = [env.request.open_timeout, env.request.read_timeout] if env.method == :get
          end
        end
        budget_client = HTTP.new(url: url, max_reconnection_wait: 0.5) { |faraday| faraday.use(middleware) }
        stub_reconnection_with_retry(300)
        resumption = stub_request(:get, url).to_return(status: 503)

        error = assert_raises(RequestHandlerError) { budget_client.send_request(request: reconnection_request) }

        assert_includes(error.message, "would exceed the 0.5 second reconnection budget")
        assert_equal(503, error.original_error.response[:status])
        assert_requested(resumption, times: 1)
        timeouts.each { |timeout| assert_operator(timeout, :<=, 0.2) }
      end

      def test_send_request_does_not_resume_again_after_a_client_error
        [400, 401, 403, 404, 405, 429].each do |status|
          WebMock.reset!
          stub_reconnection_with_retry(10)
          resumption = stub_request(:get, url).to_return(status: status)
          client.stubs(:sleep)

          error = assert_raises(RequestHandlerError) { client.send_request(request: reconnection_request) }

          assert_equal(status, error.original_error.response[:status])
          assert_requested(resumption, times: 1)
        end
      end

      def test_send_request_does_not_resume_when_the_answer_to_a_server_request_is_not_delivered
        # The server does not send the request again on a resumed stream, and would wait for its answer there.
        server_request = %(id: event-2\ndata: {"jsonrpc":"2.0","id":7,"method":"roots/list"}\n\n)
        answer = ->(request) { request.body.include?("Method not found") }

        stub_reconnection_with_retry(10)
        resumption = stub_request(:get, url).to_return(resumed_result.merge(body: server_request))
        stub_request(:post, url).with(&answer).to_raise(Errno::ECONNREFUSED)
        client.stubs(:sleep)

        assert_raises(RequestHandlerError) { client.send_request(request: reconnection_request) }
        assert_requested(resumption, times: 1)

        WebMock.reset!
        resumption = stub_request(:get, url)
        stub_request(:post, url).with(&answer).to_raise(Errno::ECONNREFUSED)
        dropping_client, = client_dropping_calls(server_request, StandardError.new("not reached"))

        assert_raises(RequestHandlerError) { dropping_client.send_request(request: reconnection_request) }
        assert_not_requested(resumption)
      end

      def test_send_request_parses_json_response_when_adapter_does_not_stream
        # The Faraday test adapter ignores `on_data`, like adapters without
        # streaming support; the body must be read from `response.body`.
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do
            [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: { tools: [] } }.to_json]
          end
        end
        client = HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }

        response = client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })

        assert_equal({ "jsonrpc" => "2.0", "result" => { "tools" => [] } }, response)
      end

      def test_send_request_parses_a_json_body_with_a_parser_taking_keyword_options_only
        # json 3.0 accepts parser options as keywords only, and Faraday's json response middleware
        # passes them as a positional Hash, which Ruby 3 no longer converts. The stand-in parser has
        # the json 3.0 signature, so the body must reach `JSON.parse` through the client's own call.
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do
            [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: { tools: [] } }.to_json]
          end
        end
        client = HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }
        parse = JSON.method(:parse)
        keyword_options_only_parse = ->(source, **options) { parse.call(source, **options) }

        response = JSON.stub(:parse, keyword_options_only_parse) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_equal({ "jsonrpc" => "2.0", "result" => { "tools" => [] } }, response)
      end

      def test_send_request_mirrors_x_mcp_header_params_into_mcp_param_headers
        # SEP-2243: on a modern connection, `tools/list` teaches the transport the `x-mcp-header`
        # declarations, and the following `tools/call` mirrors the annotated arguments into
        # `Mcp-Param-*` headers.
        call_headers = nil
        client = mcp_param_test_client(
          tools: [mcp_param_annotated_tool],
          on_call: ->(headers) { call_headers = headers },
        )
        client.connect(mode: :modern)

        client.send_request(request: { jsonrpc: "2.0", id: 1, method: "tools/list" })
        client.send_request(request: {
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: {
            name: "test_custom_headers",
            arguments: { region: "us-west1", priority: 42, non_ascii_val: "Hello, 世界", null_val: nil },
          },
        })

        assert_equal("us-west1", call_headers["Mcp-Param-Region"])
        assert_equal("42", call_headers["Mcp-Param-Priority"])
        assert_equal("=?base64?#{["Hello, 世界"].pack("m0")}?=", call_headers["Mcp-Param-NonAsciiVal"])
        refute(call_headers.key?("Mcp-Param-NullVal"), "a null argument must omit its header")
      end

      def test_a_call_without_an_argument_whose_name_is_not_valid_utf_8_is_sent_with_the_other_headers
        tool = {
          name: "regional",
          inputSchema: {
            type: "object",
            properties: {
              regionPLACEHOLDER: { type: "string", "x-mcp-header": "Region" },
              tier: { type: "string", "x-mcp-header": "Tier" },
            },
          },
        }

        # The property name carries a byte that is not valid UTF-8, which only a raw body can hold.
        listing = { tools: [tool] }.to_json.sub("PLACEHOLDER", "\xFF")
        call_headers = nil
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do |env|
            case JSON.parse(env.request_body)["method"]
            when "server/discover"
              discover = { supportedVersions: ["2026-07-28"], capabilities: { tools: {} }, ttlMs: 0, cacheScope: "private" }
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: discover }.to_json]
            when "tools/list"
              [200, { "Content-Type" => "application/json" }, "{\"jsonrpc\":\"2.0\",\"result\":#{listing}}"]
            else
              call_headers = env.request_headers
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: { content: [] } }.to_json]
            end
          end
        end
        client = HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }
        client.connect(mode: :modern)

        client.send_request(request: { jsonrpc: "2.0", id: 1, method: "tools/list" })
        client.send_request(request: {
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: { name: "regional", arguments: { tier: "gold" } },
        })

        assert_equal(["Mcp-Param-Tier"], call_headers.keys.select { |key| key.start_with?("Mcp-Param-") })
        assert_equal("gold", call_headers["Mcp-Param-Tier"])
      end

      def test_send_request_mirrors_nothing_for_a_tool_with_an_invalid_x_mcp_header_declaration
        # An invalid tool definition (here a case-insensitive duplicate) mirrors nothing rather than
        # emitting a partial or malformed header set.
        invalid_tool = {
          name: "invalid_duplicate",
          inputSchema: {
            type: "object",
            properties: {
              one: { type: "string", "x-mcp-header": "Region" },
              two: { type: "string", "x-mcp-header": "REGION" },
            },
          },
        }
        call_headers = nil
        client = mcp_param_test_client(tools: [invalid_tool], on_call: ->(headers) { call_headers = headers })
        client.connect(mode: :modern)

        client.send_request(request: { jsonrpc: "2.0", id: 1, method: "tools/list" })
        client.send_request(request: {
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: { name: "invalid_duplicate", arguments: { one: "a", two: "b" } },
        })

        refute(call_headers.keys.any? { |key| key.start_with?("Mcp-Param-") })
        assert_equal("tools/call", call_headers["Mcp-Method"])
      end

      def test_send_request_mirrors_nothing_on_a_legacy_connection
        # The custom headers exist on the modern lifecycle only (SEP-2243), matching
        # the TypeScript and Python SDKs: without modern adoption nothing is learned or mirrored.
        call_headers = nil
        client = mcp_param_test_client(
          tools: [mcp_param_annotated_tool],
          on_call: ->(headers) { call_headers = headers },
        )

        client.send_request(request: { jsonrpc: "2.0", id: 1, method: "tools/list" })
        client.send_request(request: {
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: { name: "test_custom_headers", arguments: { region: "us-west1" } },
        })

        refute(call_headers.keys.any? { |key| key.start_with?("Mcp-Param-") })
        assert_equal("tools/call", call_headers["Mcp-Method"])
      end

      def test_send_request_prunes_declarations_dropped_by_a_complete_listing
        # A complete (uncursored, `nextCursor`-less) listing is the full tool universe,
        # so declarations of unlisted tools are stale and stop mirroring.
        call_headers = nil
        listings = [[mcp_param_annotated_tool], []]
        client = mcp_param_test_client(
          tools: -> { listings.shift || [] },
          on_call: ->(headers) { call_headers = headers },
        )
        client.connect(mode: :modern)

        client.send_request(request: { jsonrpc: "2.0", id: 1, method: "tools/list" })
        client.send_request(request: { jsonrpc: "2.0", id: 2, method: "tools/list" })
        client.send_request(request: {
          jsonrpc: "2.0",
          id: 3,
          method: "tools/call",
          params: { name: "test_custom_headers", arguments: { region: "us-west1" } },
        })

        refute(call_headers.keys.any? { |key| key.start_with?("Mcp-Param-") })
      end

      def test_send_request_parses_sse_response_when_adapter_does_not_stream
        sse_body = "event: message\n" \
          'data: {"jsonrpc":"2.0","id":"test_id","result":{"tools":[]}}' \
          "\n\n"
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do
            [200, { "Content-Type" => "text/event-stream" }, sse_body]
          end
        end
        client = HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }

        response = client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })

        assert_equal({ "tools" => [] }, response["result"])
      end

      def test_sse_stream_parses_buffered_chunks_when_env_is_unavailable
        # Faraday < 2.1 invokes `on_data` without `env`; the content type
        # cannot be detected, so SSE chunks accumulate in the buffer and are
        # parsed by the `ingest_pending!` fallback.
        stream = HTTP.const_get(:SSEStream).new(abortable: true)
        chunk = "data: {\"jsonrpc\":\"2.0\",\"id\":\"test_id\",\"result\":{}}\n\n"

        stream.on_data.call(chunk, chunk.bytesize)

        assert_nil(stream.response)
        assert_equal(chunk, stream.buffer)

        stream.ingest_pending!(nil)

        assert_equal({ "jsonrpc" => "2.0", "id" => "test_id", "result" => {} }, stream.response)
        assert_empty(stream.buffer)
      end

      def test_sse_stream_forgets_what_an_earlier_connection_buffered
        # Faraday < 2.1 buffers the body of an error response like any other, and the reconnection after it adds to that.
        stream = HTTP.const_get(:SSEStream).new(abortable: true)
        error_body = '{"error":"invalid_token"}'
        chunk = "data: {\"jsonrpc\":\"2.0\",\"id\":\"test_id\",\"result\":{}}\n\n"

        stream.on_data.call(error_body, error_body.bytesize)
        stream.reset_parser!
        stream.on_data.call(chunk, chunk.bytesize)
        stream.ingest_pending!(nil)

        assert_equal({ "jsonrpc" => "2.0", "id" => "test_id", "result" => {} }, stream.response)
      end

      def test_send_request_rejects_sse_event_exceeding_max_message_bytes
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }
        client = HTTP.new(url: url, max_message_bytes: 64)

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "data: #{"a" * 128}\n",
        )

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_includes(error.message, "Server SSE event exceeds 64 bytes")
        assert_equal(:internal_error, error.error_type)
      end

      def test_send_request_rejects_json_body_exceeding_max_message_bytes
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }
        client = HTTP.new(url: url, max_message_bytes: 64)

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { tools: ["a" * 128] } }.to_json,
        )

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
        assert_equal(:internal_error, error.error_type)
      end

      def test_send_request_accepts_sse_events_that_each_stay_within_max_message_bytes
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }
        client = HTTP.new(url: url, max_message_bytes: 256)

        # The notifications and the response together exceed the limit; each event stays
        # under it, so dispatched events must not count against the ones that follow.
        notification = { jsonrpc: "2.0", method: "notifications/progress", params: { token: "a" * 100 } }.to_json
        sse_body = "data: #{notification}\n\n" * 3 +
          "data: {\"jsonrpc\":\"2.0\",\"id\":\"test_id\",\"result\":{\"tools\":[]}}\n\n"

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        response = client.send_request(request: request)

        assert_equal({ "tools" => [] }, response["result"])
      end

      def test_send_notification_rejects_response_body_exceeding_max_message_bytes
        notification = {
          jsonrpc: "2.0",
          method: MCP::Methods::NOTIFICATIONS_CANCELLED,
          params: { requestId: "req-1" },
        }
        client = HTTP.new(url: url, max_message_bytes: 64)

        stub_request(:post, url).with(body: notification.to_json).to_return(status: 202, body: "a" * 128)

        error = assert_raises(RequestHandlerError) do
          client.send_notification(notification: notification)
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
        assert_equal(:internal_error, error.error_type)
      end

      def test_send_request_rejects_pong_acknowledgement_exceeding_max_message_bytes
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/list",
        }
        client = HTTP.new(url: url, max_message_bytes: 128)

        server_ping = { jsonrpc: "2.0", id: 7, method: "ping" }
        tools_result = { jsonrpc: "2.0", id: "test_id", result: { tools: [] } }
        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "data: #{server_ping.to_json}\n\ndata: #{tools_result.to_json}\n\n",
        )

        pong = { jsonrpc: "2.0", id: 7, result: {} }
        stub_request(:post, url).with(body: pong.to_json).to_return(status: 202, body: "a" * 256)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: request)
        end

        assert_includes(error.message, "Server response body exceeds 128 bytes")
        assert_equal(:internal_error, error.error_type)
      end

      def test_close_rejects_response_body_exceeding_max_message_bytes_and_still_clears_state
        client = HTTP.new(url: url, max_message_bytes: 64)
        stub_initialize
        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        stub_request(:delete, url).to_return(status: 200, body: "a" * 128)

        error = assert_raises(RequestHandlerError) do
          client.close
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
        assert_nil(client.session_id)
      end

      def test_send_notification_bounds_sse_framed_response_without_parser
        client = HTTP.new(url: url, max_message_bytes: 64)
        notification = { jsonrpc: "2.0", method: MCP::Methods::NOTIFICATIONS_CANCELLED }
        stub_event_stream_parser_unavailable
        stub_request(:post, url).with(body: notification.to_json).to_return(
          status: 202,
          headers: { "Content-Type" => "text/event-stream" },
          body: "data: {}\n\n" * 16,
        )

        error = assert_raises(RequestHandlerError) do
          client.send_notification(notification: notification)
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
        assert_equal(:internal_error, error.error_type)
      end

      def test_pong_acknowledgement_bounds_sse_framed_response_without_parser
        client = HTTP.new(url: url, max_message_bytes: 64)
        server_ping = { "jsonrpc" => "2.0", "id" => 7, "method" => "ping" }
        pong = { jsonrpc: "2.0", id: 7, result: {} }
        stub_event_stream_parser_unavailable
        stub_request(:post, url).with(body: pong.to_json).to_return(
          status: 202,
          headers: { "Content-Type" => "text/event-stream" },
          body: "data: {}\n\n" * 16,
        )

        error = assert_raises(HTTP.const_get(:MessageTooLargeError)) do
          client.send(:dispatch_server_request, server_ping)
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
      end

      def test_close_bounds_sse_framed_response_without_parser
        client = HTTP.new(url: url, max_message_bytes: 64)
        stub_initialize
        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
        stub_event_stream_parser_unavailable
        stub_request(:delete, url).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "data: {}\n\n" * 16,
        )

        error = assert_raises(RequestHandlerError) do
          client.close
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
      end

      def test_discarded_responses_within_limit_do_not_load_parser
        client = HTTP.new(url: url, max_message_bytes: 64)
        stub_initialize
        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
        stub_event_stream_parser_unavailable
        stub_request(:post, url).to_return(
          status: 202,
          headers: { "Content-Type" => "text/event-stream" },
          body: "data: {}\n\n" * 4,
        )
        stub_request(:delete, url).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "data: {}\n\n" * 4,
        )

        notification = { jsonrpc: "2.0", method: MCP::Methods::NOTIFICATIONS_CANCELLED }
        assert_nil(client.send_notification(notification: notification))
        client.send(:dispatch_server_request, { "jsonrpc" => "2.0", "id" => 7, "method" => "ping" })
        client.close

        assert_requested(:post, url, times: 3)
        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
      end

      def test_discarded_response_reader_counts_bytes_across_chunks
        client = HTTP.new(url: url, max_message_bytes: 64)
        reader = client.send(:bounded_on_data)
        reader.call("é" * 16, 0)
        reader.call("é" * 16, 0)

        error = assert_raises(HTTP.const_get(:MessageTooLargeError)) do
          reader.call("a", 0)
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
        client.send(:bounded_on_data).call("a" * 64, 0)
      end

      def test_discarded_response_reader_bounds_the_whole_sse_framed_body
        client = HTTP.new(url: url, max_message_bytes: 64)
        reader = client.send(:bounded_on_data)
        env = stub(response_headers: { "content-type" => "text/event-stream" })
        chunk = "data: {}\n\n" * 4
        reader.call(chunk, chunk.bytesize, env)

        error = assert_raises(HTTP.const_get(:MessageTooLargeError)) do
          reader.call(chunk, chunk.bytesize * 2, env)
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
      end

      def test_close_applies_response_size_limit_before_status_errors
        [404, 405, 500].each do |status|
          client = HTTP.new(url: url, max_message_bytes: 64)
          stub_initialize
          client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
          stub_request(:delete, url).to_return(status: status, body: "a" * 128)

          error = assert_raises(RequestHandlerError) do
            client.close
          end

          assert_includes(error.message, "Server response body exceeds 64 bytes")
          assert_equal(:internal_error, error.error_type)
          assert_nil(client.session_id)
          assert_nil(client.protocol_version)
        end
      end

      def test_close_tolerates_404_and_405_response_bodies_within_max_message_bytes
        [404, 405].each do |status|
          client = HTTP.new(url: url, max_message_bytes: 64)
          stub_initialize
          client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
          stub_request(:delete, url).to_return(status: status, body: "a" * 64)

          client.close

          assert_nil(client.session_id)
          assert_nil(client.protocol_version)
        end
      end

      def test_mixed_case_json_response
        stub_request(:post, url).to_return(
          headers: { "Content-Type" => "Application/JSON; charset=utf-8" },
          body: { jsonrpc: "2.0", id: "1", result: { tools: [] } }.to_json,
        )

        response = client.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

        assert_equal([], response.dig("result", "tools"))
      end

      def test_mixed_case_event_stream_response
        stub_request(:post, url).to_return(
          headers: { "Content-Type" => "Text/Event-Stream; charset=utf-8" },
          body: "data: #{{ jsonrpc: "2.0", id: "1", result: { tools: [] } }.to_json}\n\n",
        )

        response = client.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

        assert_equal([], response.dig("result", "tools"))
      end

      def test_media_type_names_in_parameters_or_subtypes_do_not_select_a_parser
        ["text/plain; note=application/json", "text/event-stream-extra"].each do |content_type|
          stub_request(:post, url).to_return(headers: { "Content-Type" => content_type }, body: "{}")

          error = assert_raises(RequestHandlerError) do
            client.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end

          assert_equal(:unsupported_media_type, error.error_type)
        end
      end

      def test_mixed_case_event_stream_is_parsed_as_chunks_arrive
        stream = HTTP.const_get(:SSEStream).new(abortable: false, request_id: "1")
        env = stub(response_headers: { "content-type" => "Text/Event-Stream; charset=utf-8" })
        chunk = "data: #{{ jsonrpc: "2.0", id: "1", result: {} }.to_json}\n\n"

        stream.on_data.call(chunk, chunk.bytesize, env)

        assert_equal({}, stream.response.fetch("result"))
      end

      def test_sse_stream_rejects_unterminated_event_exceeding_max_message_bytes
        stream = HTTP.const_get(:SSEStream).new(abortable: false, max_message_bytes: 64)
        env = stub(response_headers: { "content-type" => "text/event-stream" })
        chunk = "data: #{"a" * 128}"

        error = assert_raises(HTTP.const_get(:MessageTooLargeError)) do
          stream.on_data.call(chunk, chunk.bytesize, env)
        end

        assert_includes(error.message, "Server SSE event exceeds 64 bytes")
      end

      def test_sse_stream_bounds_buffered_chunks_when_env_is_unavailable
        stream = HTTP.const_get(:SSEStream).new(abortable: true, max_message_bytes: 64)

        error = assert_raises(HTTP.const_get(:MessageTooLargeError)) do
          stream.on_data.call("a" * 65, 65)
        end

        assert_includes(error.message, "Server response body exceeds 64 bytes")
      end

      def test_initialize_rejects_max_message_bytes_that_is_not_a_positive_integer
        [0, -1, nil, "4"].each do |value|
          error = assert_raises(ArgumentError) do
            HTTP.new(url: url, max_message_bytes: value)
          end

          assert_equal("max_message_bytes must be a positive Integer", error.message)
        end
      end

      def test_send_request_dispatches_server_request_to_registered_handler
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "test_client_elicitation_defaults", arguments: {} },
        }

        elicitation_request = {
          jsonrpc: "2.0",
          id: 0,
          method: "elicitation/create",
          params: {
            message: "Please accept with defaults",
            requestedSchema: {
              type: "object",
              properties: { name: { type: "string", default: "John Doe" } },
              required: [],
            },
          },
        }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = "event: message\ndata: #{elicitation_request.to_json}\n\n" \
          "event: message\ndata: #{tool_result.to_json}\n\n"

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        expected_response = {
          jsonrpc: "2.0",
          id: 0,
          result: { action: "accept", content: { name: "John Doe" } },
        }
        response_stub = stub_request(:post, url).with(
          body: expected_response.to_json,
        ).to_return(
          status: 202, body: "",
        )

        received_params = nil
        client.on_server_request("elicitation/create") do |params|
          received_params = params
          {
            action: "accept",
            content: { name: params.dig("requestedSchema", "properties", "name", "default") },
          }
        end

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(response_stub)
        assert_equal("Please accept with defaults", received_params["message"])
      end

      def test_send_request_dispatches_sampling_request_to_registered_handler
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "ask_llm", arguments: {} },
        }

        sampling_request = {
          jsonrpc: "2.0",
          id: 0,
          method: "sampling/createMessage",
          params: {
            messages: [{ role: "user", content: { type: "text", text: "Hi" } }],
            maxTokens: 100,
          },
        }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = "event: message\ndata: #{sampling_request.to_json}\n\n" \
          "event: message\ndata: #{tool_result.to_json}\n\n"

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        expected_response = {
          jsonrpc: "2.0",
          id: 0,
          result: {
            role: "assistant",
            content: { type: "text", text: "Hello there" },
            model: "test-model",
            stopReason: "endTurn",
          },
        }
        response_stub = stub_request(:post, url).with(
          body: expected_response.to_json,
        ).to_return(status: 202, body: "")

        received_params = nil
        client.on_server_request("sampling/createMessage") do |params|
          received_params = params
          {
            role: "assistant",
            content: { type: "text", text: "Hello there" },
            model: "test-model",
            stopReason: "endTurn",
          }
        end

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(response_stub)
        assert_equal(100, received_params["maxTokens"])
      end

      def test_send_request_answers_a_server_ping_with_an_empty_result
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "some_tool", arguments: {} },
        }

        server_ping = { jsonrpc: "2.0", id: 7, method: "ping" }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = <<~BODY
          event: message
          data: #{server_ping.to_json}

          event: message
          data: #{tool_result.to_json}

        BODY

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        pong = { jsonrpc: "2.0", id: 7, result: {} }
        pong_stub = stub_request(:post, url).with(
          body: pong.to_json,
        ).to_return(status: 202, body: "")

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(pong_stub)
      end

      def test_a_server_request_whose_integer_id_is_beyond_128_bits_is_not_answered
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "some_tool", arguments: {} } }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = <<~BODY
          event: message
          data: {"jsonrpc":"2.0","id":#{2**128},"method":"ping"}

          event: message
          data: #{tool_result.to_json}

        BODY
        stub_request(:post, url).with(body: request.to_json).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        # Any pong would be a POST that no stub matches, which WebMock raises on.
        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
      end

      def test_send_request_raises_for_a_request_json_cannot_write
        # A cursor as JSON parsing hands it over: bytes that are not valid UTF-8, or a number too large for a Float.
        ["cursor\xFF", JSON.parse("1e400")].each do |cursor|
          request = { jsonrpc: "2.0", id: "test_id", method: "tools/list", params: { cursor: cursor } }

          # Nothing is sent: a POST would match no stub, which WebMock raises on.
          error = assert_raises(RequestHandlerError) { client.send_request(request: request) }

          assert_equal("The tools/list request cannot be written as JSON", error.message)
          assert_equal(:internal_error, error.error_type)
          assert_equal({ method: "tools/list", params: { cursor: cursor } }, error.request)
          assert_kind_of(JSON::GeneratorError, error.original_error)
        end
      end

      def test_send_notification_raises_for_a_notification_json_cannot_write
        notification = { jsonrpc: "2.0", method: "notifications/progress", params: { progressToken: "token\xFF", progress: 1 } }

        error = assert_raises(RequestHandlerError) { client.send_notification(notification: notification) }

        assert_equal("The notifications/progress notification cannot be written as JSON", error.message)
        assert_kind_of(JSON::GeneratorError, error.original_error)
      end

      def test_an_answer_to_a_server_request_that_json_cannot_write_is_sent_as_an_internal_error
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "some_tool", arguments: {} } }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = "data: {\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"roots/list\"}\n\n" \
          "data: #{tool_result.to_json}\n\n"
        stub_request(:post, url).with(body: request.to_json).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )
        answer = stub_request(:post, url).with(
          body: { jsonrpc: "2.0", id: 7, error: { code: -32603, message: "Internal error" } }.to_json,
        ).to_return(status: 202, body: "")
        client.on_server_request("roots/list") { |_params| { roots: [{ uri: "file:///root\xFF" }] } }

        original_verbose = $VERBOSE
        $VERBOSE = false
        response = nil
        _out, warning = capture_io { response = client.send_request(request: request) }
        $VERBOSE = original_verbose

        # The call was sent and answered, so it returns its result.
        assert_equal({ "content" => [] }, response["result"])
        assert_requested(answer)
        assert_equal("MCP::Client::HTTP: the answer to a server request cannot be written as JSON: JSON::GeneratorError\n", warning)
      end

      def test_a_server_request_whose_id_cannot_be_written_back_is_not_answered
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "some_tool", arguments: {} } }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }

        # `1e400` parses as an infinite Float, which JSON cannot write back.
        ["1e400", "-1e400"].each do |id|
          ["ping", "elicitation/create"].each do |method|
            sse_body = <<~BODY
              event: message
              data: {"jsonrpc":"2.0","id":#{id},"method":"#{method}","params":{}}

              event: message
              data: #{tool_result.to_json}

            BODY
            stub_request(:post, url).with(body: request.to_json).to_return(
              status: 200,
              headers: { "Content-Type" => "text/event-stream" },
              body: sse_body,
            )

            # Any answer would be a POST that no stub matches, which WebMock raises on.
            response = client.send_request(request: request)

            assert_equal({ "content" => [] }, response["result"], "id: #{id}, method: #{method}")
          end
        end
      end

      def test_a_server_request_whose_id_holds_what_json_cannot_write_is_not_answered
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "some_tool", arguments: {} } }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }

        # A String that is not valid UTF-8, on its own or inside an array or an object, and a number inside an array
        # that JSON cannot write.
        ["\"s\xFF\"", "[\"s\xFF\"]", "{\"a\":\"s\xFF\"}", "[1e400]"].product(["ping", "elicitation/create"]).each do |id, method|
          sse_body = "data: {\"jsonrpc\":\"2.0\",\"id\":#{id},\"method\":\"#{method}\",\"params\":{}}\n\n" \
            "data: #{tool_result.to_json}\n\n"
          stub_request(:post, url).with(body: request.to_json).to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: sse_body.b,
          )

          # Any answer would be a POST that no stub matches, which WebMock raises on.
          response = client.send_request(request: request)

          assert_equal({ "content" => [] }, response["result"], "id: #{id.b.inspect}, method: #{method}")
        end
      end

      def test_a_server_request_whose_method_is_not_valid_utf_8_is_answered_with_method_not_found
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "some_tool", arguments: {} } }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = "data: {\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"roots\xFF/list\"}\n\n" \
          "data: #{tool_result.to_json}\n\n"
        stub_request(:post, url).with(body: request.to_json).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body.b,
        )
        answer = stub_request(:post, url).with do |req|
          body = JSON.parse(req.body)
          body["id"] == 7 && body.dig("error", "code") == -32601 && body.dig("error", "message").start_with?("Method not found: roots")
        end.to_return(status: 202, body: "")

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(answer)
      end

      def test_send_request_skips_a_response_carrying_another_request_id
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "some_tool", arguments: {} } }
        other_result = { jsonrpc: "2.0", id: "other_id", result: { content: [{ type: "text", text: "other" }] } }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = <<~BODY
          event: message
          data: #{other_result.to_json}

          event: message
          data: #{tool_result.to_json}

        BODY
        stub_request(:post, url).with(body: request.to_json).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        response = client.send_request(request: request)

        assert_equal("test_id", response["id"])
        assert_equal({ "content" => [] }, response["result"])
      end

      def test_send_request_takes_an_error_response_carrying_no_id
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "some_tool", arguments: {} } }
        error_response = { jsonrpc: "2.0", id: nil, error: { code: -32600, message: "Invalid Request" } }
        stub_request(:post, url).with(body: request.to_json).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "event: message\ndata: #{error_response.to_json}\n\n",
        )

        response = client.send_request(request: request)

        assert_equal({ "code" => -32600, "message" => "Invalid Request" }, response["error"])
      end

      def test_a_registered_ping_handler_overrides_the_default_pong
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "some_tool", arguments: {} },
        }

        server_ping = { jsonrpc: "2.0", id: 8, method: "ping" }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = <<~BODY
          event: message
          data: #{server_ping.to_json}

          event: message
          data: #{tool_result.to_json}

        BODY

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        expected_response = { jsonrpc: "2.0", id: 8, result: { custom: "pong" } }
        response_stub = stub_request(:post, url).with(
          body: expected_response.to_json,
        ).to_return(status: 202, body: "")

        client.on_server_request("ping") { { custom: "pong" } }

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(response_stub)
      end

      def test_a_ping_with_a_malformed_id_is_answered_with_method_not_found
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "some_tool", arguments: {} },
        }

        # A Hash id is not a JSON-RPC id; the reference SDKs reject such frames at schema
        # validation, so the default pong does not fire and the frame falls through.
        server_ping = { jsonrpc: "2.0", id: { x: 1 }, method: "ping" }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = <<~BODY
          event: message
          data: #{server_ping.to_json}

          event: message
          data: #{tool_result.to_json}

        BODY

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        expected_error = {
          jsonrpc: "2.0",
          id: { x: 1 },
          error: {
            code: JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND,
            message: "Method not found: ping",
          },
        }
        error_stub = stub_request(:post, url).with(
          body: expected_error.to_json,
        ).to_return(status: 202, body: "")

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(error_stub)
      end

      def test_send_request_answers_unregistered_server_request_with_method_not_found
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "some_tool", arguments: {} },
        }

        server_request = {
          jsonrpc: "2.0",
          id: 5,
          method: "sampling/createMessage",
          params: {},
        }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = "event: message\ndata: #{server_request.to_json}\n\n" \
          "event: message\ndata: #{tool_result.to_json}\n\n"

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        expected_error_response = {
          jsonrpc: "2.0",
          id: 5,
          error: { code: -32601, message: "Method not found: sampling/createMessage" },
        }
        error_stub = stub_request(:post, url).with(
          body: expected_error_response.to_json,
        ).to_return(
          status: 202, body: "",
        )

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(error_stub)
      end

      def test_send_request_answers_raising_handler_with_internal_error
        original_verbose = $VERBOSE
        $VERBOSE = false

        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "some_tool", arguments: {} },
        }

        server_request = {
          jsonrpc: "2.0",
          id: 9,
          method: "elicitation/create",
          params: { message: "boom\r\n\e[31m" },
        }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = "event: message\ndata: #{server_request.to_json}\n\n" \
          "event: message\ndata: #{tool_result.to_json}\n\n"

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        expected_error_response = {
          jsonrpc: "2.0",
          id: 9,
          error: { code: -32603, message: "Internal error" },
        }
        error_stub = stub_request(:post, url).with(
          body: expected_error_response.to_json,
        ).to_return(
          status: 202, body: "",
        )

        client.on_server_request("elicitation/create") { |params| raise params["message"] }

        assert_output("", "MCP::Client::HTTP: error handling elicitation/create request: RuntimeError: \"boom\\r\\n\\e[31m\"\n") do
          response = client.send_request(request: request)

          assert_equal({ "content" => [] }, response["result"])
          assert_requested(error_stub)
        end
      ensure
        $VERBOSE = original_verbose
      end

      def test_send_request_answers_server_request_error_with_its_code
        request = {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "ask_llm", arguments: {} },
        }

        server_request = {
          jsonrpc: "2.0",
          id: 11,
          method: "sampling/createMessage",
          params: {},
        }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        sse_body = "event: message\ndata: #{server_request.to_json}\n\n" \
          "event: message\ndata: #{tool_result.to_json}\n\n"

        stub_request(:post, url).with(
          body: request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )

        expected_error_response = {
          jsonrpc: "2.0",
          id: 11,
          error: { code: -1, message: "User rejected sampling request" },
        }
        error_stub = stub_request(:post, url).with(
          body: expected_error_response.to_json,
        ).to_return(
          status: 202, body: "",
        )

        client.on_server_request("sampling/createMessage") do
          raise MCP::Client::ServerRequestError.new("User rejected sampling request", code: -1)
        end

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        assert_requested(error_stub)
      end

      def test_on_server_request_requires_a_block
        assert_raises(ArgumentError) do
          client.on_server_request("elicitation/create")
        end
      end

      def test_registering_a_handler_after_connect_listens_on_standalone_get_stream
        stub_initialize
        stub_notification
        stub_request(:delete, url).to_return(status: 200)

        elicitation_request = {
          jsonrpc: "2.0",
          id: 7,
          method: "elicitation/create",
          params: {
            message: "Please accept with defaults",
            requestedSchema: {
              type: "object",
              properties: { name: { type: "string", default: "John Doe" } },
              required: [],
            },
          },
        }
        stub_request(:get, url)
          .with(
            headers: { "Accept" => "text/event-stream", "Mcp-Session-Id" => "session-abc" },
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: "event: message\ndata: #{elicitation_request.to_json}\n\n",
          )

        expected_response = {
          jsonrpc: "2.0",
          id: 7,
          result: { action: "accept", content: { name: "John Doe" } },
        }
        response_stub = stub_request(:post, url).with(
          body: expected_response.to_json,
        ).to_return(
          status: 202, body: "",
        )

        client.connect
        client.on_server_request("elicitation/create") do |params|
          {
            action: "accept",
            content: { name: params.dig("requestedSchema", "properties", "name", "default") },
          }
        end

        wait_until { requested?(response_stub) }

        assert_requested(response_stub)
      ensure
        client.close
      end

      def test_connect_listens_on_standalone_get_stream_when_a_handler_is_registered
        stub_initialize
        stub_notification
        stub_request(:delete, url).to_return(status: 200)

        get_stub = stub_request(:get, url).with(
          headers: { "Accept" => "text/event-stream" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "",
        )

        client.on_server_request("elicitation/create") { { action: "decline" } }

        assert_not_requested(:get, url)

        client.connect

        wait_until { requested?(get_stub) }

        assert_requested(get_stub)
      ensure
        client.close
      end

      def test_listener_stops_after_consecutive_connection_failures
        stub_initialize
        stub_notification
        stub_request(:delete, url).to_return(status: 200)
        stub_request(:get, url).to_return(status: 500)

        client.stubs(:sleep)
        client.connect
        client.on_server_request("elicitation/create") { { action: "decline" } }
        listener = client.instance_variable_get(:@listener).thread

        wait_until { !listener.alive? }

        assert_requested(:get, url, times: HTTP::MAX_RECONNECTION_ATTEMPTS)
      ensure
        client.close
      end

      def test_listener_failure_count_resets_after_a_successful_stream
        stub_initialize
        stub_notification
        stub_request(:delete, url).to_return(status: 200)
        stub_request(:get, url).to_return(
          { status: 500 },
          { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "" },
          { status: 500 },
          { status: 500 },
        )

        client.stubs(:sleep)
        client.connect
        client.on_server_request("elicitation/create") { { action: "decline" } }
        listener = client.instance_variable_get(:@listener).thread

        wait_until { !listener.alive? }

        # Without the reset, the second failure (the third request) would
        # already reach the cap and the fourth request would never be made.
        assert_requested(:get, url, times: 4)
      ensure
        client.close
      end

      def test_listener_stops_immediately_when_server_does_not_offer_a_get_stream
        stub_initialize
        stub_notification
        stub_request(:delete, url).to_return(status: 200)
        stub_request(:get, url).to_return(status: 405)

        client.stubs(:sleep)
        client.connect
        client.on_server_request("elicitation/create") { { action: "decline" } }
        listener = client.instance_variable_get(:@listener).thread

        wait_until { !listener.alive? }

        assert_requested(:get, url, times: 1)
      ensure
        client.close
      end

      def test_listener_keeps_reconnecting_when_open_streams_drop
        event = "id: 1\nretry: 100\ndata: \n\n"
        open_and_drop = lambda do |socket|
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          socket.write("#{event.bytesize.to_s(16)}\r\n#{event}\r\n")
        end

        with_listener_streams(open_and_drop) do |listener_client, opened|
          wait_until { opened.size >= 4 }

          assert_predicate(listener_client.instance_variable_get(:@listener).thread, :alive?)
        end
      end

      def test_listener_stops_when_streams_drop_without_ever_carrying_data
        drop_before_data = lambda do |socket|
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
        end

        with_listener_streams(drop_before_data) do |listener_client, opened|
          listener = listener_client.instance_variable_get(:@listener).thread
          wait_until { !listener.alive? }

          assert_equal(HTTP::MAX_RECONNECTION_ATTEMPTS, opened.size)
        end
      end

      def test_listener_resets_failure_count_after_dropped_open_stream_and_stops_on_later_failures
        event = "id: 1\nretry: 100\ndata: \n\n"
        refuse = ->(socket) { socket.write("HTTP/1.1 500 Error\r\nContent-Length: 0\r\n\r\n") }
        open_and_drop = lambda do |socket|
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          socket.write("#{event.bytesize.to_s(16)}\r\n#{event}\r\n")
        end

        with_listener_streams(refuse, open_and_drop, refuse) do |listener_client, opened|
          listener = listener_client.instance_variable_get(:@listener).thread
          wait_until { !listener.alive? }

          assert_equal(4, opened.size)
        end
      end

      def test_listener_stops_when_error_responses_carry_event_stream_data
        error_event = "data: error\n\n"
        error_stream = lambda do |socket|
          socket.write("HTTP/1.1 500 Error\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          socket.write("#{error_event.bytesize.to_s(16)}\r\n#{error_event}\r\n0\r\n\r\n")
        end

        with_listener_streams(error_stream) do |listener_client, opened|
          listener = listener_client.instance_variable_get(:@listener).thread
          wait_until { !listener.alive? }

          assert_equal(HTTP::MAX_RECONNECTION_ATTEMPTS, opened.size)
        end
      end

      def test_listener_stops_when_answers_to_server_requests_cannot_be_delivered
        request = "data: #{{ jsonrpc: "2.0", id: "e1", method: "elicitation/create", params: {} }.to_json}\n\n"
        open_and_ask = lambda do |socket|
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          socket.write("#{request.bytesize.to_s(16)}\r\n#{request}\r\n0\r\n\r\n")
        end

        with_listener_streams(open_and_ask, answer_status: "500 Error") do |listener_client, opened|
          listener = listener_client.instance_variable_get(:@listener).thread
          wait_until { !listener.alive? }

          assert_equal(HTTP::MAX_RECONNECTION_ATTEMPTS, opened.size)
        end
      end

      def test_listener_keeps_reconnecting_when_open_streams_drop_after_an_answered_request
        request = "data: #{{ jsonrpc: "2.0", id: "e1", method: "elicitation/create", params: {} }.to_json}\n\n"
        open_ask_and_drop = lambda do |socket|
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          socket.write("#{request.bytesize.to_s(16)}\r\n#{request}\r\n")
        end

        with_listener_streams(open_ask_and_drop) do |listener_client, opened|
          wait_until { opened.size >= 4 }

          assert_predicate(listener_client.instance_variable_get(:@listener).thread, :alive?)
        end
      end

      def test_listener_keeps_reconnecting_when_open_streams_drop_after_an_undelivered_answer
        request = "data: #{{ jsonrpc: "2.0", id: "e1", method: "elicitation/create", params: {} }.to_json}\n\n"
        write_stream = lambda do |socket, event|
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          socket.write("#{event.bytesize.to_s(16)}\r\n#{event}\r\n")
        end
        open_and_ask = ->(socket) { write_stream.call(socket, request) }
        open_and_drop = ->(socket) { write_stream.call(socket, ": keepalive\n\n") }

        with_listener_streams(open_and_ask, open_and_drop, answer_status: "500 Error") do |listener_client, opened|
          wait_until { opened.size >= 5 }

          assert_predicate(listener_client.instance_variable_get(:@listener).thread, :alive?)
        end
      end

      def test_captures_session_id_and_protocol_version_on_initialize
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "session-abc",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        assert_equal("session-abc", client.session_id)
        assert_equal("2025-11-25", client.protocol_version)
      end

      def test_initialize_returns_promptly_and_captures_session_id_when_sse_stream_stays_open
        require "socket"

        hold_seconds = 5
        seen_session_ids = []
        WebMock.disable!
        server = TCPServer.new("127.0.0.1", 0)
        connection_threads = []
        server_thread = Thread.new do
          2.times do |index|
            socket = server.accept
            connection_threads << Thread.new(socket, index) do |conn, conn_index|
              request_headers = {}
              conn.gets
              while (line = conn.gets) && line != "\r\n"
                name, value = line.split(": ", 2)
                request_headers[name.downcase] = value&.strip
              end
              content_length = request_headers["content-length"].to_i
              conn.read(content_length) if content_length.positive?
              seen_session_ids << request_headers["mcp-session-id"]
              if conn_index.zero?
                event = 'data: {"jsonrpc":"2.0","id":"1","result":{"protocolVersion":"2025-11-25"}}' + "\n\n"
                conn.write(
                  "HTTP/1.1 200 OK\r\n" \
                    "Content-Type: text/event-stream\r\n" \
                    "Mcp-Session-Id: session-held-open\r\n" \
                    "Connection: close\r\n\r\n",
                )
                conn.write(event)
                conn.flush
                sleep(hold_seconds)
              else
                body = { jsonrpc: "2.0", result: { tools: [] } }.to_json
                conn.write(
                  "HTTP/1.1 200 OK\r\n" \
                    "Content-Type: application/json\r\n" \
                    "Content-Length: #{body.bytesize}\r\n" \
                    "Connection: close\r\n\r\n#{body}",
                )
              end
              conn.close
            end
          end
        rescue IOError, SystemCallError
          nil
        end
        begin
          held_client = HTTP.new(url: "http://127.0.0.1:#{server.addr[1]}/")
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          held_client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          assert_operator(elapsed, :<, hold_seconds / 2.0, "initialize waited for the held-open SSE stream to close")
          assert_equal("session-held-open", held_client.session_id)
          assert_equal("2025-11-25", held_client.protocol_version)
          held_client.send_request(request: { jsonrpc: "2.0", id: "2", method: "tools/list" })
          server_thread.join(5)
          assert_equal("session-held-open", seen_session_ids[1])
        ensure
          connection_threads.each(&:kill)
          connection_threads.each { |thread| thread.join(1) }
          server_thread.kill
          server.close unless server.closed?
        end
      ensure
        WebMock.enable!
      end

      def test_initialize_retries_through_oauth_when_sse_answer_is_401
        require "socket"

        WebMock.disable!
        server = TCPServer.new("127.0.0.1", 0)
        connection_threads = []
        server_thread = Thread.new do
          2.times do |index|
            socket = server.accept
            connection_threads << Thread.new(socket, index) do |conn, conn_index|
              conn.gets
              headers = {}
              while (line = conn.gets) && line != "\r\n"
                name, value = line.split(": ", 2)
                headers[name.downcase] = value&.strip
              end
              length = headers["content-length"].to_i
              conn.read(length) if length.positive?
              if conn_index.zero?
                event = 'data: {"jsonrpc":"2.0","id":"1","error":{"code":-32001,"message":"unauthorized"}}' + "\n\n"
                conn.write(
                  "HTTP/1.1 401 Unauthorized\r\n" \
                    "Content-Type: text/event-stream\r\n" \
                    "Connection: close\r\n\r\n#{event}",
                )
              else
                event = 'data: {"jsonrpc":"2.0","id":"1","result":{"protocolVersion":"2025-11-25"}}' + "\n\n"
                conn.write(
                  "HTTP/1.1 200 OK\r\n" \
                    "Content-Type: text/event-stream\r\n" \
                    "Mcp-Session-Id: session-after-retry\r\n" \
                    "Connection: close\r\n\r\n#{event}",
                )
              end
              conn.close
            end
          end
        rescue IOError, SystemCallError
          nil
        end
        begin
          oauth_client = HTTP.new(url: "http://127.0.0.1:#{server.addr[1]}/", oauth: Struct.new(:access_token).new)
          oauth_calls = 0
          oauth_client.define_singleton_method(:run_oauth_flow!) { |unauthorized_error:| oauth_calls += 1 }
          oauth_client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
          server_thread.join(5)
          assert_equal(1, oauth_calls, "the 401 must reach the OAuth retry instead of being returned as a response")
          assert_equal("session-after-retry", oauth_client.session_id)
          assert_equal("2025-11-25", oauth_client.protocol_version)
        ensure
          connection_threads.each(&:kill)
          connection_threads.each { |thread| thread.join(1) }
          server_thread.kill
          server.close unless server.closed?
        end
      ensure
        WebMock.enable!
      end

      def test_includes_session_and_protocol_version_headers_after_initialize
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "session-abc",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        stub_request(:post, url)
          .with(
            headers: {
              "Mcp-Session-Id" => "session-abc",
              "MCP-Protocol-Version" => "2025-11-25",
            },
          )
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "2", method: "tools/list" })
      end

      def test_adopts_a_counter_offered_protocol_version_from_the_handshake
        # A server may answer `initialize` with a version other than the one offered, and everything
        # after the handshake speaks the answer rather than the offer. This server counter-offers
        # a handshake version to clients asking `initialize` for a modern one, which only resolves
        # anything because clients behave this way.
        counter_offered = "2025-06-18"
        refute_equal(
          counter_offered,
          MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION,
          "the counter-offer has to differ from the offer for this to test anything",
        )

        offered = nil
        stub_request(:post, url).with do |req|
          body = JSON.parse(req.body)
          offered = body.dig("params", "protocolVersion") if body["method"] == "initialize"
          body["method"] == "initialize"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
          body: { jsonrpc: "2.0", result: { protocolVersion: counter_offered } }.to_json,
        )
        stub_notification

        client.connect

        assert_equal(MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, offered)
        assert_equal(counter_offered, client.protocol_version)

        # Scoped to the body as well: `notifications/initialized` already went out under
        # the adopted version, and a header-only stub would count that too.
        header_stub = stub_request(:post, url).with(
          headers: { "MCP-Protocol-Version" => counter_offered },
        ) do |req|
          JSON.parse(req.body)["method"] == "tools/list"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
        )

        client.send_request(request: { jsonrpc: "2.0", id: "2", method: "tools/list" })

        assert_requested(header_stub)
      end

      def test_does_not_send_protocol_version_header_before_initialize
        stub_request(:post, url)
          .with { |req| !req.headers.keys.map(&:downcase).include?("mcp-protocol-version") }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
      end

      def test_ignores_empty_session_id_header
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        assert_nil(client.session_id)
      end

      def test_session_id_not_overwritten_by_subsequent_responses
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "original-session",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        assert_equal("original-session", client.session_id)

        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "different-session",
            },
            body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "2", method: "tools/list" })

        assert_equal("original-session", client.session_id)
      end

      def test_stateless_server_without_session_id_header
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        assert_nil(client.session_id)
        assert_equal("2025-11-25", client.protocol_version)
      end

      def test_clears_session_state_on_404
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "session-abc",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })

        assert_equal("session-abc", client.session_id)

        stub_request(:post, url).to_return(status: 404)

        assert_raises(SessionExpiredError) do
          client.send_request(request: { jsonrpc: "2.0", id: "2", method: "tools/list" })
        end

        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
      end

      def test_close_sends_delete_with_session_headers
        initialize_session

        stub_request(:delete, url)
          .with(
            headers: {
              "Mcp-Session-Id" => "session-abc",
              "MCP-Protocol-Version" => "2025-11-25",
            },
          )
          .to_return(status: 200)

        client.close
      end

      def test_close_clears_session_state
        initialize_session
        stub_request(:delete, url).to_return(status: 200)

        client.close

        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
      end

      def test_close_without_session_is_noop
        client.close

        assert_not_requested(:delete, url)
        assert_nil(client.session_id)
      end

      def test_close_clears_stateless_connection_state
        stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "initialize" }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )
        stub_notification

        client.connect
        client.close

        assert_not_requested(:delete, url)
        refute_predicate(client, :connected?)
        assert_nil(client.protocol_version)
        assert_nil(client.server_info)
      end

      def test_close_tolerates_405_response
        initialize_session
        stub_request(:delete, url).to_return(status: 405)

        client.close

        assert_nil(client.session_id)
      end

      def test_close_tolerates_404_response
        initialize_session
        stub_request(:delete, url).to_return(status: 404)

        client.close

        assert_nil(client.session_id)
      end

      def test_close_propagates_server_error_and_still_clears_state
        initialize_session
        stub_request(:delete, url).to_return(status: 500)

        assert_raises(Faraday::ServerError) do
          client.close
        end

        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
      end

      def test_close_propagates_unauthorized_and_still_clears_state
        initialize_session
        stub_request(:delete, url).to_return(status: 401)

        assert_raises(Faraday::UnauthorizedError) do
          client.close
        end

        assert_nil(client.session_id)
      end

      def test_close_redacts_the_authorization_header_from_the_propagated_error
        client = HTTP.new(url: url, headers: { "Authorization" => "Bearer secret-token" })
        stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
          body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
        )
        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
        stub_request(:delete, url).to_return(status: 401)

        error = assert_raises(Faraday::UnauthorizedError) do
          client.close
        end

        assert_equal("[redacted]", error.response[:request][:headers]["Authorization"])

        # Only the `Authorization` header is replaced; the session header stays as it was sent.
        assert_equal("session-abc", error.response[:request][:headers]["Mcp-Session-Id"])
        refute_includes(error.inspect, "secret-token")
      end

      def test_close_propagates_connection_failure_and_still_clears_state
        initialize_session
        stub_request(:delete, url).to_raise(Faraday::ConnectionFailed.new("connection refused"))

        assert_raises(Faraday::ConnectionFailed) do
          client.close
        end

        assert_nil(client.session_id)
      end

      def test_close_is_idempotent
        initialize_session
        stub_request(:delete, url).to_return(status: 200)

        client.close
        client.close

        assert_requested(:delete, url, times: 1)
      end

      def test_connect_performs_initialize_handshake
        init_stub = stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "initialize" }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "s1" },
            body: {
              jsonrpc: "2.0",
              result: {
                protocolVersion: "2025-11-25",
                capabilities: { tools: {} },
                serverInfo: { name: "test-server", version: "1.0" },
              },
            }.to_json,
          )

        notification_stub = stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "notifications/initialized" }
          .to_return(status: 202, body: "")

        result = client.connect

        assert_requested(init_stub)
        assert_requested(notification_stub)
        assert_equal("2025-11-25", result["protocolVersion"])
        assert_equal({ "tools" => {} }, result["capabilities"])
        assert_equal({ "name" => "test-server", "version" => "1.0" }, result["serverInfo"])
      end

      def test_connect_caches_server_info
        stub_initialize
        stub_notification

        client.connect

        assert_equal("2025-11-25", client.server_info["protocolVersion"])
      end

      def test_connect_uses_default_client_info_and_protocol_version
        notification_stub = stub_notification

        init_stub = stub_request(:post, url)
          .with do |req|
            body = JSON.parse(req.body)
            body["method"] == "initialize" &&
              body["params"]["protocolVersion"] == MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION &&
              body["params"]["clientInfo"] == { "name" => "mcp-ruby-client", "version" => MCP::VERSION } &&
              body["params"]["capabilities"] == {}
          end
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { protocolVersion: MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION } }.to_json,
          )

        client.connect

        assert_requested(init_stub)
        assert_requested(notification_stub)
      end

      def test_connect_accepts_custom_parameters
        notification_stub = stub_notification

        init_stub = stub_request(:post, url)
          .with do |req|
            body = JSON.parse(req.body)
            body["method"] == "initialize" &&
              body["params"]["protocolVersion"] == "2025-03-26" &&
              body["params"]["clientInfo"] == { "name" => "my-app", "version" => "9.9" } &&
              body["params"]["capabilities"] == { "roots" => { "listChanged" => true } }
          end
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-03-26" } }.to_json,
          )

        client.connect(
          client_info: { name: "my-app", version: "9.9" },
          protocol_version: "2025-03-26",
          capabilities: { roots: { listChanged: true } },
        )

        assert_requested(init_stub)
        assert_requested(notification_stub)
      end

      def test_connect_offers_the_latest_handshake_version_by_default
        # The handshake negotiates legacy versions only (SEP-2575 era model); modern versions are
        # selected via `mode: :modern`/`:auto`, so the default offer is the latest handshake version.
        offered = nil
        init_stub = stub_request(:post, url).with do |req|
          body = JSON.parse(req.body)
          offered = body.dig("params", "protocolVersion") if body["method"] == "initialize"
          body["method"] == "initialize"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
        )
        stub_notification

        client.connect

        assert_requested(init_stub)
        assert_equal(MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, offered)
      end

      def test_connect_rejects_a_modern_protocol_version_in_the_initialize_result
        # A server answering `initialize` with a modern version is refused like an unknown one:
        # the handshake settles on a legacy version by definition, and the TypeScript and Python clients
        # refuse a modern counter-offer the same way.
        init_stub = stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "initialize" }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2026-07-28" } }.to_json,
          )

        error = assert_raises(RequestHandlerError) do
          client.connect
        end

        assert_includes(error.message, "2026-07-28")
        assert_requested(init_stub)
      end

      def test_connect_raises_argument_error_for_an_explicit_modern_protocol_version_on_the_legacy_handshake
        error = assert_raises(ArgumentError) do
          client.connect(protocol_version: "2026-07-28", mode: :legacy)
        end

        assert_includes(error.message, "cannot be negotiated through the legacy `initialize` handshake")
      end

      def test_connect_does_not_warn_for_deprecated_capabilities_when_negotiated_protocol_version_is_older
        notification_stub = stub_notification

        init_stub = stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "initialize" }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        assert_no_deprecation_warning do
          client.connect(capabilities: { roots: { listChanged: true }, sampling: {} })
        end

        assert_requested(init_stub)
        assert_requested(notification_stub)
      end

      def test_connect_is_idempotent
        init_stub = stub_initialize
        notification_stub = stub_notification

        first_result = client.connect
        second_result = client.connect

        assert_same(first_result, second_result)
        assert_requested(init_stub, times: 1)
        assert_requested(notification_stub, times: 1)
      end

      def test_connect_raises_on_jsonrpc_error_response
        stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
          body: { jsonrpc: "2.0", error: { code: -32602, message: "Unsupported protocol version" } }.to_json,
        )

        error = assert_raises(RequestHandlerError) do
          client.connect
        end

        assert_includes(error.message, "Unsupported protocol version")
        refute_predicate(client, :connected?)
        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
        assert_nil(client.server_info)
      end

      def test_connect_legacy_raises_on_a_malformed_json_rpc_error
        stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
          body: { jsonrpc: "2.0", error: nil }.to_json,
        )

        error = assert_raises(RequestHandlerError) { client.connect(mode: :legacy) }

        assert_includes(error.message, "malformed JSON-RPC error object")
        assert_equal({ method: "initialize" }, error.request)
        refute_predicate(client, :connected?)
        assert_nil(client.session_id)
      end

      def test_connect_raises_on_missing_result
        stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
          body: { jsonrpc: "2.0", id: "x" }.to_json,
        )

        error = assert_raises(RequestHandlerError) do
          client.connect
        end

        assert_includes(error.message, "missing result in response")
        refute_predicate(client, :connected?)
        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
        assert_nil(client.server_info)
      end

      def test_connect_legacy_raises_on_a_result_that_is_not_an_object
        ["x", 5, true, [1], [], 1.5].each do |result|
          stub_request(:post, url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
            body: { jsonrpc: "2.0", id: "x", result: result }.to_json,
          )
          client = HTTP.new(url: url)

          error = assert_raises(RequestHandlerError) { client.connect(mode: :legacy) }

          assert_includes(error.message, "missing result in response")
          refute_predicate(client, :connected?)
          assert_nil(client.session_id)
          assert_nil(client.protocol_version)
        end
      end

      def test_connect_raises_on_unsupported_negotiated_protocol_version
        stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "initialize" }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2099-01-01" } }.to_json,
          )

        error = assert_raises(RequestHandlerError) do
          client.connect
        end

        assert_includes(error.message, 'unsupported protocol version "2099-01-01"')
        refute_predicate(client, :connected?)
        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
        assert_nil(client.server_info)
      end

      def test_connect_clears_session_when_initialized_notification_fails
        stub_initialize
        stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "notifications/initialized" }
          .to_return(status: 500)

        assert_raises(RequestHandlerError) do
          client.connect
        end

        refute_predicate(client, :connected?)
        assert_nil(client.session_id)
        assert_nil(client.protocol_version)
        assert_nil(client.server_info)
      end

      def test_connected_lifecycle
        refute_predicate(client, :connected?)

        stub_initialize
        stub_notification
        client.connect

        assert_predicate(client, :connected?)

        stub_request(:delete, url).to_return(status: 200)
        client.close

        refute_predicate(client, :connected?)
      end

      def test_connect_modern_probes_discover_and_adopts_the_modern_lifecycle
        discover_stub = stub_discover

        result = client.connect(mode: :modern)

        assert_requested(discover_stub)
        assert_predicate(client, :connected?)
        assert_predicate(client, :modern?)
        assert_equal(["2026-07-28"], result["supportedVersions"])
        assert_equal(result, client.server_info)
        assert_equal("2026-07-28", client.protocol_version)
      end

      def test_modern_requests_carry_the_envelope_and_matching_header
        stub_discover
        client.connect(
          mode: :modern,
          client_info: { name: "my-app", version: "9.9" },
          capabilities: { elicitation: {} },
        )

        request_stub = stub_request(:post, url).with do |req|
          body = JSON.parse(req.body)
          meta = body.dig("params", "_meta")
          body["method"] == "tools/list" &&
            req.headers["Mcp-Protocol-Version"] == "2026-07-28" &&
            meta == {
              "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
              "io.modelcontextprotocol/clientInfo" => { "name" => "my-app", "version" => "9.9" },
              "io.modelcontextprotocol/clientCapabilities" => { "elicitation" => {} },
            }
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { tools: [] } }.to_json,
        )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

        assert_requested(request_stub)
      end

      def test_connect_modern_fails_without_a_mutual_modern_version
        stub_request(:post, url).with do |req|
          JSON.parse(req.body)["method"] == "server/discover"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { supportedVersions: ["2025-11-25"] } }.to_json,
        )

        error = assert_raises(RequestHandlerError) { client.connect(mode: :modern) }

        assert_includes(error.message, "no mutually supported modern protocol version")
        refute_predicate(client, :connected?)
        refute_predicate(client, :modern?)
      end

      def test_connect_auto_falls_back_to_the_legacy_handshake_on_discovery_errors
        stub_request(:post, url).with do |req|
          JSON.parse(req.body)["method"] == "server/discover"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", error: { code: -32601, message: "Method not found" } }.to_json,
        )
        init_stub = stub_initialize
        notification_stub = stub_notification

        result = client.connect(mode: :auto)

        assert_requested(init_stub)
        assert_requested(notification_stub)
        refute_predicate(client, :modern?)
        assert_predicate(client, :connected?)
        assert_equal("2025-11-25", result["protocolVersion"])
      end

      def test_connect_handles_a_malformed_json_rpc_error_from_discovery
        stub_request(:post, url).with do |req|
          JSON.parse(req.body)["method"] == "server/discover"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", error: [] }.to_json,
        )

        error = assert_raises(RequestHandlerError) { client.connect(mode: :modern) }

        assert_includes(error.message, "malformed JSON-RPC error object")
        assert_equal({ method: "server/discover" }, error.request)
        refute_predicate(client, :modern?)

        init_stub = stub_initialize
        notification_stub = stub_notification
        result = client.connect(mode: :auto)

        assert_requested(init_stub)
        assert_requested(notification_stub)
        assert_equal("2025-11-25", result["protocolVersion"])
        refute_predicate(client, :modern?)
      end

      def test_connect_auto_falls_back_when_discovery_lacks_a_mutual_modern_version
        # Rollout tolerance: a server may answer discovery while only serving legacy versions;
        # auto mode falls back to the legacy handshake.
        stub_request(:post, url).with do |req|
          JSON.parse(req.body)["method"] == "server/discover"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { supportedVersions: ["2025-11-25"] } }.to_json,
        )
        init_stub = stub_initialize
        stub_notification

        client.connect(mode: :auto)

        assert_requested(init_stub)
        refute_predicate(client, :modern?)
        assert_predicate(client, :connected?)
      end

      def test_connect_rejects_unknown_modes_and_legacy_versions_for_modern_mode
        assert_raises(ArgumentError) { client.connect(mode: :bogus) }
        assert_raises(ArgumentError) { client.connect(mode: :modern, protocol_version: "2025-11-25") }
      end

      def test_connect_auto_propagates_the_discovery_failure_for_an_explicitly_modern_version
        # An explicitly requested modern version is never downgraded by the fallback:
        # the legacy handshake cannot negotiate it, so the probe's failure is the real answer.
        stub_request(:post, url).with do |req|
          JSON.parse(req.body)["method"] == "server/discover"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", result: { supportedVersions: ["2025-11-25"] } }.to_json,
        )

        error = assert_raises(RequestHandlerError) do
          client.connect(mode: :auto, protocol_version: "2026-07-28")
        end

        assert_includes(error.message, "no mutually supported modern protocol version")
        refute_predicate(client, :connected?)
      end

      def test_connect_modern_warns_for_deprecated_capabilities
        # SEP-2577 deprecates roots and sampling at 2026-07-28, the revision every
        # modern connection speaks.
        stub_discover

        assert_deprecation_warning(/MCP Roots .*2026-07-28.*MCP Sampling .*2026-07-28/m) do
          client.connect(mode: :modern, capabilities: { roots: { listChanged: true }, sampling: {} })
        end

        assert_predicate(client, :modern?)
      end

      def test_reconnect_after_close
        stub_initialize
        stub_notification
        client.connect
        stub_request(:delete, url).to_return(status: 200)
        client.close

        stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "initialize" }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "s2" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.connect

        assert_predicate(client, :connected?)
        assert_equal("s2", client.session_id)
      end

      def test_close_allows_reinitializing_a_fresh_session
        initialize_session
        stub_request(:delete, url).to_return(status: 200)
        client.close

        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "session-xyz",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "2", method: "initialize" })

        assert_equal("session-xyz", client.session_id)
        assert_equal("2025-11-25", client.protocol_version)
      end

      def test_send_notification_posts_body_and_accepts_202
        notification = {
          jsonrpc: "2.0",
          method: MCP::Methods::NOTIFICATIONS_CANCELLED,
          params: { requestId: "req-1", reason: "user cancel" },
        }

        stub_request(:post, url).with(body: notification.to_json).to_return(status: 202, body: "")

        result = client.send_notification(notification: notification)

        assert_nil(result, "send_notification must return nil")
      end

      def test_send_notification_surfaces_faraday_errors
        notification = {
          jsonrpc: "2.0",
          method: MCP::Methods::NOTIFICATIONS_CANCELLED,
          params: { requestId: "req-1" },
        }

        stub_request(:post, url).to_return(status: 500)

        error = assert_raises(RequestHandlerError) do
          client.send_notification(notification: notification)
        end

        assert_equal(:internal_error, error.error_type)
        assert_match(%r{notifications/cancelled}, error.message)
      end

      def test_send_request_raises_error_for_a_json_response_that_is_not_json_rpc_2_0
        bodies = [
          { result: { tools: [] } },
          { jsonrpc: "1.0", result: { tools: [] } },
          { jsonrpc: 2.0, result: { tools: [] } },
          { error: { code: -32600, message: "Invalid request" } },
          [{ jsonrpc: "2.0", result: { tools: [] } }],
          "tools",
        ]

        bodies.each do |body|
          stub_request(:post, url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: body.to_json,
          )

          error = assert_raises(RequestHandlerError, body.inspect) do
            client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
          end

          assert_equal('Server response is not a valid JSON-RPC 2.0 message: "jsonrpc" must be "2.0"', error.message)
          assert_equal(:parse_error, error.error_type)
          assert_equal({ method: "tools/list", params: nil }, error.request)
        end
      end

      def test_send_request_raises_error_for_a_json_response_that_is_not_json_rpc_2_0_when_adapter_does_not_stream
        # The Faraday test adapter ignores `on_data`. A String body is parsed by the client;
        # a Hash body stands for one that a JSON middleware of the customizer parsed already.
        [{ result: { tools: [] } }.to_json, { "result" => { "tools" => [] } }].each do |body|
          stubs = Faraday::Adapter::Test::Stubs.new do |stub|
            stub.post("/") { [200, { "Content-Type" => "application/json" }, body] }
          end
          client = HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }

          error = assert_raises(RequestHandlerError, body.inspect) do
            client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
          end

          assert_includes(error.message, "not a valid JSON-RPC 2.0 message")
          assert_equal(:parse_error, error.error_type)
        end
      end

      def test_send_request_does_not_check_the_body_answering_a_notification
        stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: "{}",
        )

        response = client.send_request(request: { jsonrpc: "2.0", method: "notifications/initialized" })

        assert_empty(response)
      end

      def test_connect_succeeds_when_the_initialized_notification_is_acknowledged_with_any_2xx
        # The spec has the server answer a notification with 202 and no body; the TypeScript and Python
        # clients accept any 2xx, whatever the body, and some hosted servers answer an empty 200.
        acknowledgements = [
          { status: 200, headers: {}, body: "" },
          { status: 204, headers: {}, body: "" },
          { status: 200, headers: { "Content-Type" => "text/plain" }, body: "OK" },
        ]
        acknowledgements.each do |acknowledgement|
          WebMock.reset!

          stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "initialize" }.to_return do |req|
            {
              status: 200,
              headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
              body: { jsonrpc: "2.0", id: JSON.parse(req.body)["id"], result: { protocolVersion: "2025-11-25" } }.to_json,
            }
          end

          stub_request(:post, url).with { |req|
            JSON.parse(req.body)["method"] == "notifications/initialized"
          }.to_return(**acknowledgement)

          client = HTTP.new(url: url)
          client.connect(mode: :legacy)

          assert_predicate(client, :connected?, acknowledgement.inspect)
          assert_equal("session-abc", client.session_id)
        end
      end

      def test_send_request_returns_nil_for_a_notification_answered_with_an_sse_stream_carrying_no_response
        # A primed stream that closes without a response would make a request reconnect; a notification has
        # no response to resume for, so the stream is its acknowledgement.
        stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\nretry: 100\ndata:\n\n",
        )

        response = client.send_request(request: { jsonrpc: "2.0", method: "notifications/initialized" })

        assert_nil(response)
        assert_not_requested(:get, url)
      end

      def test_send_request_still_raises_for_a_notification_answered_with_a_3xx
        # Only a success status acknowledges a notification; a redirect, which the transport does not follow,
        # keeps its handling, on both the body-less and the SSE path.
        answers = [
          { status: 302, headers: { "Location" => "https://example.com/elsewhere" }, body: "", error_type: :unsupported_media_type },
          { status: 302, headers: { "Content-Type" => "text/event-stream" }, body: "data:\n\n", error_type: :parse_error },
        ]
        answers.each do |answer|
          stub_request(:post, url).to_return(status: answer[:status], headers: answer[:headers], body: answer[:body])

          error = assert_raises(RequestHandlerError, answer.inspect) do
            client.send_request(request: { jsonrpc: "2.0", method: "notifications/initialized" })
          end

          assert_equal(answer[:error_type], error.error_type)
        end
      end

      def test_send_request_raises_error_for_a_request_answered_without_a_json_or_sse_body
        [{ status: 200, headers: {}, body: "" }, { status: 204, headers: {}, body: "" }].each do |answer|
          stub_request(:post, url).to_return(**answer)

          error = assert_raises(RequestHandlerError, answer.inspect) do
            client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
          end

          assert_equal(:unsupported_media_type, error.error_type)
        end
      end

      def test_send_request_raises_error_for_an_sse_response_that_is_not_json_rpc_2_0
        # The first response-shaped event settles the exchange, so the valid one after it changes nothing.
        sse_body = <<~SSE
          data: {"id":"test_id","result":{"tools":[]}}

          data: {"jsonrpc":"2.0","id":"test_id","result":{"tools":[]}}

        SSE
        stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: sse_body,
        )
        get_stub = stub_request(:get, url)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        assert_equal('Server response is not a valid JSON-RPC 2.0 message: "jsonrpc" must be "2.0"', error.message)
        assert_equal(:parse_error, error.error_type)
        assert_not_requested(get_stub)
      end

      def test_send_request_raises_error_for_an_sse_response_that_is_not_json_rpc_2_0_when_adapter_does_not_stream
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do
            [200, { "Content-Type" => "text/event-stream" }, %(data: {"id":"test_id","result":{"tools":[]}}\n\n)]
          end
        end
        client = HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })
        end

        # The message tells this rejection apart from a stream that held no response, which is a `:parse_error` too.
        assert_includes(error.message, "not a valid JSON-RPC 2.0 message")
        assert_equal(:parse_error, error.error_type)
      end

      def test_send_request_raises_error_for_a_response_that_is_not_json_rpc_2_0_on_the_reconnected_stream
        stub_request(:post, url).with(
          body: reconnection_request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\nretry: 100\ndata:\n\n",
        )
        get_stub = stub_request(:get, url).with(
          headers: { "Last-Event-ID" => "event-1" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: %(id: event-2\ndata: {"id":"test_id","result":{"content":[]}}\n\n),
        )

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: reconnection_request)
        end

        assert_includes(error.message, "not a valid JSON-RPC 2.0 message")

        # The rejection ends the exchange; the client does not reconnect again for another answer.
        assert_requested(get_stub, times: 1)
      end

      def test_send_request_does_not_dispatch_a_server_request_that_is_not_json_rpc_2_0
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "ask", arguments: {} } }
        server_request = { id: 0, method: "elicitation/create", params: { message: "?" } }
        tool_result = { jsonrpc: "2.0", id: "test_id", result: { content: [] } }
        post_stub = stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "event: message\ndata: #{server_request.to_json}\n\nevent: message\ndata: #{tool_result.to_json}\n\n",
        )
        handled = false
        client.on_server_request("elicitation/create") { handled = true }

        response = client.send_request(request: request)

        assert_equal({ "content" => [] }, response["result"])
        refute(handled)

        # Neither a handler result nor an error was POSTed back.
        assert_requested(post_stub, times: 1)
      end

      def test_listener_skips_a_server_request_that_is_not_json_rpc_2_0
        stub_initialize
        stub_notification
        stub_request(:delete, url).to_return(status: 200)

        skipped = { id: 6, method: "elicitation/create", params: { message: "skipped" } }
        answered = { jsonrpc: "2.0", id: 7, method: "elicitation/create", params: { message: "answered" } }
        stub_request(:get, url).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "event: message\ndata: #{skipped.to_json}\n\nevent: message\ndata: #{answered.to_json}\n\n",
        )
        skipped_stub = stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["id"] == 6 }
          .to_return(status: 202, body: "")
        answered_stub = stub_request(:post, url).with(
          body: { jsonrpc: "2.0", id: 7, result: { action: "accept", content: { message: "answered" } } }.to_json,
        ).to_return(
          status: 202, body: "",
        )

        client.connect
        client.on_server_request("elicitation/create") do |params|
          { action: "accept", content: { message: params["message"] } }
        end

        # The events arrive in order, so the first one has been passed over by the time the second is answered.
        wait_until { requested?(answered_stub) }

        refute(requested?(skipped_stub))
      ensure
        client.close
      end

      def test_connect_raises_on_an_initialize_response_that_is_not_json_rpc_2_0
        answers = {
          "application/json" => { result: { protocolVersion: "2025-11-25" } }.to_json,
          # The `initialize` stream is read to its end instead of being aborted at the response.
          "text/event-stream" => %(data: {"result":{"protocolVersion":"2025-11-25"}}\n\n),
        }
        answers.each do |content_type, body|
          stub_request(:post, url).with { |req|
            JSON.parse(req.body)["method"] == "initialize"
          }.to_return(
            status: 200,
            headers: { "Content-Type" => content_type, "Mcp-Session-Id" => "session-abc" },
            body: body,
          )
          client = HTTP.new(url: url)

          error = assert_raises(RequestHandlerError, content_type) { client.connect }

          assert_includes(error.message, "not a valid JSON-RPC 2.0 message")
          refute_predicate(client, :connected?)

          # Nothing is learned from a rejected response.
          assert_nil(client.session_id)
          assert_nil(client.protocol_version)
          assert_nil(client.server_info)
        end
      end

      def test_connect_modern_raises_on_a_discover_response_that_is_not_json_rpc_2_0
        stub_discover_that_is_not_json_rpc_2_0

        error = assert_raises(RequestHandlerError) { client.connect(mode: :modern) }

        assert_includes(error.message, "not a valid JSON-RPC 2.0 message")
        refute_predicate(client, :modern?)
        refute_predicate(client, :connected?)
      end

      def test_connect_auto_falls_back_when_the_discover_response_is_not_json_rpc_2_0
        stub_discover_that_is_not_json_rpc_2_0
        stub_initialize
        stub_notification

        result = client.connect(mode: :auto)

        assert_equal("2025-11-25", result["protocolVersion"])
        refute_predicate(client, :modern?)
        assert_predicate(client, :connected?)
      end

      def test_send_request_raises_error_for_a_response_that_is_not_json_rpc_2_0_on_a_modern_connection
        stub_discover
        stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "tools/list" }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { result: { tools: [] } }.to_json,
          )
        client.connect(mode: :modern)

        error = assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: 1, method: "tools/list" })
        end

        assert_includes(error.message, "not a valid JSON-RPC 2.0 message")
        assert_predicate(client, :modern?)
      end

      def test_list_tools_rejects_a_non_object_result_on_a_modern_connection
        # The transport reads the `x-mcp-header` declarations out of a `tools/list` body before the client validates it,
        # so a result that is not an object must get past it for the client to refuse.
        stub_discover
        client.connect(mode: :modern)

        [[], "bad", 123, true, false].each do |result|
          stub_request(:post, url).with(body: hash_including(method: "tools/list")).to_return do |request|
            {
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: { jsonrpc: "2.0", id: JSON.parse(request.body)["id"], result: result }.to_json,
            }
          end

          assert_raises(MCP::Client::ValidationError, result.inspect) { MCP::Client.new(transport: client).list_tools }
        end
      end

      def test_send_request_learns_no_x_mcp_header_declarations_from_a_rejected_tools_list
        call_headers = nil
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do |env|
            case JSON.parse(env.request_body)["method"]
            when "server/discover"
              discover = { supportedVersions: ["2026-07-28"], capabilities: { tools: {} }, ttlMs: 0, cacheScope: "private" }
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: discover }.to_json]
            when "tools/list"
              [200, { "Content-Type" => "application/json" }, { result: { tools: [mcp_param_annotated_tool] } }.to_json]
            else
              call_headers = env.request_headers
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: { content: [] } }.to_json]
            end
          end
        end
        client = HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }
        client.connect(mode: :modern)

        assert_raises(RequestHandlerError) do
          client.send_request(request: { jsonrpc: "2.0", id: 1, method: "tools/list" })
        end
        client.send_request(request: {
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: { name: "test_custom_headers", arguments: { region: "us-west1" } },
        })

        refute(call_headers.key?("Mcp-Param-Region"), "a rejected listing must teach no header declarations")
      end

      def test_a_listing_with_an_x_mcp_header_that_is_not_valid_utf_8_forgets_that_tool_and_learns_the_others
        tool = ->(name, header) do
          { name: name, inputSchema: { type: "object", properties: { region: { type: "string", "x-mcp-header": header } } } }
        end
        # The second listing carries a byte that is not valid UTF-8, which only a raw body can hold.
        listings = [
          { tools: [tool.call("changing", "Region")] }.to_json,
          { tools: [tool.call("changing", "RegionPLACEHOLDER"), tool.call("steady", "Zone")] }.to_json.sub("PLACEHOLDER", "\xFF"),
        ]
        call_headers = {}
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do |env|
            request = JSON.parse(env.request_body)
            case request["method"]
            when "server/discover"
              discover = { supportedVersions: ["2026-07-28"], capabilities: { tools: {} }, ttlMs: 0, cacheScope: "private" }
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: discover }.to_json]
            when "tools/list"
              [200, { "Content-Type" => "application/json" }, "{\"jsonrpc\":\"2.0\",\"result\":#{listings.shift}}"]
            else
              call_headers[request.dig("params", "name")] = env.request_headers
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: { content: [] } }.to_json]
            end
          end
        end
        client = HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }
        client.connect(mode: :modern)

        2.times { |index| client.send_request(request: { jsonrpc: "2.0", id: index, method: "tools/list" }) }
        ["changing", "steady"].each_with_index do |name, index|
          client.send_request(request: {
            jsonrpc: "2.0",
            id: 10 + index,
            method: "tools/call",
            params: { name: name, arguments: { region: "us-west1" } },
          })
        end

        refute(call_headers["changing"].keys.any? { |key| key.start_with?("Mcp-Param-") })
        assert_equal("us-west1", call_headers["steady"]["Mcp-Param-Zone"])
      end

      def test_call_tool_raises_when_the_response_is_not_json_rpc_2_0
        stub_initialize
        stub_notification
        stub_request(:post, url).with { |req|
          JSON.parse(req.body)["method"] == "tools/call"
        }.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { result: { content: [{ type: "text", text: "ok" }] } }.to_json,
        )
        mcp_client = Client.new(transport: client)
        mcp_client.connect(mode: :legacy)

        error = assert_raises(RequestHandlerError) { mcp_client.call_tool(name: "echo", arguments: {}) }

        assert_includes(error.message, "not a valid JSON-RPC 2.0 message")
      end

      def test_cancelling_a_modern_request_closes_its_response_stream
        with_cancellable_server do |server_url, started, cancelled, release, methods|
          mcp_client = Client.new(transport: HTTP.new(url: server_url) { |faraday| faraday.options.timeout = 10 })
          mcp_client.connect(mode: :modern)
          existing = Thread.list
          cancellation = MCP::Cancellation.new
          slow = Thread.new do
            mcp_client.call_tool(name: "slow", arguments: {}, progress_token: "slow", cancellation: cancellation)
          rescue MCP::CancelledError => e
            e
          end
          steady = Thread.new do
            mcp_client.call_tool(name: "steady", arguments: {}, progress_token: "steady", cancellation: MCP::Cancellation.new)
          end
          wait_until { started.size == 2 }

          assert_equal(2, requests_being_read(existing))

          cancellation.cancel(reason: "no longer needed")

          assert_instance_of(MCP::CancelledError, slow.join(2)&.value)
          wait_until(timeout: 2) { !cancelled.empty? }

          assert_equal("The response stream was closed", cancelled.pop)
          wait_until(timeout: 2) { requests_being_read(existing) == 1 }
          release << :go

          assert_equal("steady", steady.join(5)&.value&.dig("result", "content", 0, "text"))
          release << :go

          assert_equal("steady", mcp_client.call_tool(name: "steady", arguments: {}).dig("result", "content", 0, "text"))
          assert_equal(["server/discover", "tools/call", "tools/call", "tools/call"], Array.new(methods.size) { methods.pop }.sort)
        end
      end

      def test_cancelling_a_modern_request_does_not_interrupt_a_middleware_of_the_application
        sections = Queue.new
        gate = Queue.new
        middleware = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            next @app.call(env) unless env.body.to_s.include?("slow")

            sections << :before
            Timeout.timeout(5) { gate.pop }
            sections << :prepared
            begin
              @app.call(env)
            ensure
              sleep(0.05)
              sections << :after
            end
          end
        end

        with_cancellable_server do |server_url, started, cancelled|
          transport = HTTP.new(url: server_url) { |faraday| faraday.use(middleware) }
          aborted = Queue.new
          transport.define_singleton_method(:abort_cancelled_request) do |**options|
            super(**options).tap { aborted << :aborted }
          end
          mcp_client = Client.new(transport: transport)
          mcp_client.connect(mode: :modern)
          existing = Thread.list
          call = lambda do |cancellation|
            Thread.new do
              mcp_client.call_tool(name: "slow", arguments: {}, progress_token: "slow", cancellation: cancellation)
            rescue MCP::CancelledError => e
              e
            end
          end

          during_the_request = MCP::Cancellation.new
          slow = call.call(during_the_request)
          gate << :go
          wait_until { !started.empty? }
          during_the_request.cancel

          assert_instance_of(MCP::CancelledError, slow.join(2)&.value)
          Timeout.timeout(2) { aborted.pop }
          wait_until(timeout: 2) { !cancelled.empty? }
          wait_until(timeout: 2) { requests_being_read(existing).zero? }

          assert_equal([:before, :prepared, :after], Array.new(sections.size) { sections.pop })

          started.clear
          before_the_request = MCP::Cancellation.new
          slow = call.call(before_the_request)
          wait_until { !sections.empty? }
          before_the_request.cancel
          Timeout.timeout(2) { aborted.pop }
          gate << :go

          assert_instance_of(MCP::CancelledError, slow.join(2)&.value)
          wait_until(timeout: 2) { requests_being_read(existing).zero? }

          assert_equal([:before, :prepared, :after], Array.new(sections.size) { sections.pop })
          assert_empty(started)
        end
      end

      def test_a_cancelled_modern_request_is_not_sent_again_by_a_middleware_that_retries
        attempts = Queue.new
        middleware = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            tries = 0
            begin
              attempts << :attempt if env.body.to_s.include?("slow")
              @app.call(env.dup)
            rescue StandardError
              tries += 1
              retry if tries < 3

              raise
            end
          end
        end

        with_cancellable_server do |server_url, started, cancelled|
          mcp_client = Client.new(transport: HTTP.new(url: server_url) { |faraday| faraday.use(middleware) })
          mcp_client.connect(mode: :modern)
          existing = Thread.list
          cancellation = MCP::Cancellation.new
          slow = Thread.new do
            mcp_client.call_tool(name: "slow", arguments: {}, progress_token: "slow", cancellation: cancellation)
          rescue MCP::CancelledError => e
            e
          end
          wait_until { !started.empty? }
          cancellation.cancel

          assert_instance_of(MCP::CancelledError, slow.join(2)&.value)
          wait_until(timeout: 2) { !cancelled.empty? }
          wait_until(timeout: 2) { requests_being_read(existing).zero? }

          assert_equal(3, attempts.size)
          assert_equal(1, started.size)
        end
      end

      def test_cancelling_a_modern_request_made_with_interrupts_masked_closes_its_response_stream
        with_cancellable_server do |server_url, started, cancelled|
          mcp_client = Client.new(transport: HTTP.new(url: server_url))
          mcp_client.connect(mode: :modern)
          existing = Thread.list
          cancellation = MCP::Cancellation.new
          slow = Thread.new do
            Thread.handle_interrupt(Exception => :never) do
              mcp_client.call_tool(name: "slow", arguments: {}, progress_token: "slow", cancellation: cancellation)
            end
          rescue MCP::CancelledError => e
            e
          end
          wait_until { !started.empty? }
          cancellation.cancel

          assert_instance_of(MCP::CancelledError, slow.join(2)&.value)
          wait_until(timeout: 2) { !cancelled.empty? }
          wait_until(timeout: 2) { requests_being_read(existing).zero? }
        end
      end

      def test_a_modern_request_aborted_before_it_is_sent_is_not_sent
        stub_discover
        client.connect(mode: :modern)
        post = stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/call" }
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "echo" } }

        assert_raises(MCP::CancelledError) do
          client.send_request(request: request) do
            assert(client.abort_cancelled_request(request_id: "test_id", thread: Thread.main))
          end
        end
        assert_not_requested(post)
      end

      def test_a_modern_request_aborted_while_a_server_request_is_answered_ends_after_the_answer
        stub_discover
        stub_request(:get, url).to_return(status: 405)
        client.connect(mode: :modern)
        stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/call" }.to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: %(data: {"jsonrpc":"2.0","id":"server_id","method":"elicitation/create","params":{}}\n\n),
        )
        answer = stub_request(:post, url).with { |req| JSON.parse(req.body)["id"] == "server_id" }.to_return(status: 202)
        threads = Queue.new
        handled = false
        client.on_server_request("elicitation/create") do
          assert(client.abort_cancelled_request(request_id: "test_id", thread: threads.pop))
          sleep(0.05)
          handled = true
          { action: "decline" }
        end
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "echo" } }
        thread = Thread.new { client.send_request(request: request) }
        thread.report_on_exception = false
        threads << thread

        assert_raises(MCP::CancelledError) { Timeout.timeout(5) { thread.value } }
        assert(handled)
        assert_requested(answer)
      end

      def test_a_modern_request_aborted_before_it_is_sent_is_not_sent_when_a_middleware_replaced_the_context
        stub_discover
        middleware = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            env.request.context = {}
            @app.call(env)
          end
        end
        transport = HTTP.new(url: url) { |faraday| faraday.use(middleware) }
        transport.connect(mode: :modern)
        post = stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/call" }
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/call", params: { name: "echo" } }

        assert_raises(MCP::CancelledError) do
          transport.send_request(request: request) do
            assert(transport.abort_cancelled_request(request_id: "test_id", thread: Thread.main))
          end
        end
        assert_not_requested(post)
      end

      def test_a_modern_request_keeps_the_context_the_application_set_on_the_connection
        stub_discover
        contexts = []
        middleware = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            contexts << env.request.context
            @app.call(env)
          end
        end
        transport = HTTP.new(url: url) do |faraday|
          faraday.options.context = { tenant: "acme" }
          faraday.use(middleware)
        end
        transport.connect(mode: :modern)
        stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/list" }.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", id: "test_id", result: { tools: [] } }.to_json,
        )

        transport.send_request(request: { jsonrpc: "2.0", id: "test_id", method: "tools/list" })

        assert_equal("acme", contexts.last[:tenant])
        assert_equal(2, contexts.last.size)
      end

      def test_a_request_id_is_abortable_again_once_its_request_has_ended
        stub_discover
        client.connect(mode: :modern)
        post = stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/list" }.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", id: "test_id", result: { tools: [] } }.to_json,
        )
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/list" }
        client.send_request(request: request)

        assert_raises(MCP::CancelledError) do
          client.send_request(request: request) do
            assert(client.abort_cancelled_request(request_id: "test_id", thread: Thread.main))
          end
        end
        assert_requested(post, times: 1)
      end

      def test_a_request_that_reuses_the_id_of_one_in_flight_does_not_take_its_abort
        stub_discover
        client.connect(mode: :modern)
        post = stub_request(:post, url).with { |req| JSON.parse(req.body)["method"] == "tools/list" }.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", id: "test_id", result: { tools: [] } }.to_json,
        )
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/list" }
        second = nil

        assert_raises(MCP::CancelledError) do
          client.send_request(request: request) do
            second = client.send_request(request: request)

            assert(client.abort_cancelled_request(request_id: "test_id", thread: Thread.main))
          end
        end
        assert_equal({ "tools" => [] }, second["result"])
        assert_requested(post, times: 1)
      end

      def test_closing_the_transport_before_the_abort_still_closes_the_response_stream
        with_cancellable_server do |server_url, started, cancelled, _release, methods|
          transport = HTTP.new(url: server_url)
          closed = Queue.new
          transport.define_singleton_method(:abort_cancelled_request) do |**options|
            Timeout.timeout(5) { closed.pop }
            super(**options)
          end
          mcp_client = Client.new(transport: transport)
          mcp_client.connect(mode: :modern)
          existing = Thread.list
          cancellation = MCP::Cancellation.new
          slow = Thread.new do
            mcp_client.call_tool(name: "slow", arguments: {}, progress_token: "slow", cancellation: cancellation)
          rescue MCP::CancelledError => e
            e
          end
          wait_until { !started.empty? }
          cancellation.cancel

          assert_instance_of(MCP::CancelledError, slow.join(2)&.value)

          transport.close
          closed << :closed
          wait_until(timeout: 2) { !cancelled.empty? }
          wait_until(timeout: 2) { requests_being_read(existing).zero? }

          assert_equal(["server/discover", "tools/call"], Array.new(methods.size) { methods.pop }.sort)
        end
      end

      def test_a_modern_request_whose_context_a_middleware_replaced_ends_when_the_server_answers
        middleware = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            env.request.context = {}
            @app.call(env)
          end
        end

        with_cancellable_server do |server_url, started, _cancelled, release, methods|
          transport = HTTP.new(url: server_url) { |faraday| faraday.use(middleware) }
          aborted = Queue.new
          transport.define_singleton_method(:abort_cancelled_request) do |**options|
            super(**options).tap { |result| aborted << result }
          end
          mcp_client = Client.new(transport: transport)
          mcp_client.connect(mode: :modern)
          existing = Thread.list
          cancellation = MCP::Cancellation.new
          steady = Thread.new do
            mcp_client.call_tool(name: "steady", arguments: {}, progress_token: "steady", cancellation: cancellation)
          rescue MCP::CancelledError => e
            e
          end
          wait_until { !started.empty? }
          cancellation.cancel

          assert_instance_of(MCP::CancelledError, steady.join(2)&.value)
          assert(Timeout.timeout(2) { aborted.pop })
          assert_equal(1, requests_being_read(existing))

          release << :go
          wait_until(timeout: 2) { requests_being_read(existing).zero? }

          assert_equal(["server/discover", "tools/call"], Array.new(methods.size) { methods.pop }.sort)
        end
      end

      def test_an_adapter_called_on_another_thread_is_not_interrupted_and_the_request_ends_cancelled
        middleware = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            thread = Thread.new { @app.call(env) }
            thread.report_on_exception = false
            thread.value
          end
        end

        with_cancellable_server do |server_url, started, _cancelled, release|
          transport = HTTP.new(url: server_url) { |faraday| faraday.use(middleware) }
          transport.connect(mode: :modern)
          request = {
            jsonrpc: "2.0",
            id: "test_id",
            method: "tools/call",
            params: { name: "steady", arguments: {}, _meta: { progressToken: "steady" } },
          }
          caller = Thread.new do
            transport.send_request(request: request)
          rescue Exception => e
            e
          end
          wait_until { !started.empty? }

          assert(transport.abort_cancelled_request(request_id: "test_id", thread: caller))
          assert_nil(caller.join(0.2))

          release << :go

          assert_instance_of(MCP::CancelledError, caller.join(2)&.value)
        end
      end

      def test_a_handler_is_not_started_when_the_abort_is_pending_as_the_handler_is_reached
        exchange = HTTP.const_get(:Exchange).new
        reached = Queue.new
        proceed = Queue.new
        started = false
        worker = Thread.new do
          exchange.request do
            exchange.reading do
              Thread.handle_interrupt(HTTP.const_get(:Exchange)::Aborted => :never) do
                reached << :reached
                proceed.pop
                exchange.answering { started = true }
              end
            end
          end
        rescue MCP::CancelledError => e
          e
        end
        Timeout.timeout(2) { reached.pop }
        exchange.abort(worker)
        proceed << :go

        assert_instance_of(MCP::CancelledError, worker.join(2)&.value)
        refute(started)
      end

      def test_a_handler_that_unmasks_interrupts_is_not_interrupted_by_an_abort
        exchange = HTTP.const_get(:Exchange).new
        started = Queue.new
        proceed = Queue.new
        finished = false
        worker = Thread.new do
          exchange.request do
            exchange.reading do
              exchange.answering do
                Thread.handle_interrupt(Exception => :immediate) do
                  started << :started
                  proceed.pop
                  sleep(0.01)
                  finished = true
                end
              end
            end
          end
        rescue MCP::CancelledError => e
          e
        end
        Timeout.timeout(2) { started.pop }
        exchange.abort(worker)
        proceed << :go

        assert_instance_of(MCP::CancelledError, worker.join(2)&.value)
        assert(finished)
      end

      def test_no_abort_is_left_pending_when_the_window_is_left
        exchange = HTTP.const_get(:Exchange).new
        mutex = exchange.instance_variable_get(:@mutex)
        in_window = Queue.new
        proceed = Queue.new
        leaving = Queue.new
        interrupted = nil
        worker = Thread.new do
          exchange.request do
            begin
              exchange.reading do
                in_window << :in_window
                proceed.pop
                leaving << :leaving
              end
            rescue MCP::CancelledError
              nil
            end
            begin
              Thread.handle_interrupt(Exception => :immediate) { sleep(0.01) }
            rescue Exception => e
              interrupted = e
            end
          end
        rescue MCP::CancelledError
          :cancelled
        end
        Timeout.timeout(2) { in_window.pop }
        mutex.synchronize do
          proceed << :go
          Timeout.timeout(2) { leaving.pop }
          Timeout.timeout(2) { Thread.pass until worker.status == "sleep" }
          exchange.instance_variable_set(:@aborted, true)
          worker.raise(HTTP.const_get(:Exchange)::Aborted)
        end

        assert_equal(:cancelled, worker.join(2)&.value)
        assert_nil(interrupted)
      end

      def test_an_abort_that_the_adapter_swallows_still_ends_the_request_and_is_raised_once
        exchange = HTTP.const_get(:Exchange).new
        entered = Queue.new
        again = Queue.new
        proceed = Queue.new
        interruptions = 0
        swallowed_as_a_standard_error = false
        worker = Thread.new do
          exchange.request do
            exchange.reading do
              begin
                entered << :entered
                sleep(2)
              rescue StandardError
                swallowed_as_a_standard_error = true
              rescue Exception
                interruptions += 1
              end
              begin
                again << :again
                proceed.pop
              rescue Exception
                interruptions += 1
              end
              :response
            end
          end
        rescue MCP::CancelledError => e
          e
        end
        Timeout.timeout(2) { entered.pop }
        exchange.abort(worker)
        Timeout.timeout(2) { again.pop }
        exchange.abort(worker)
        proceed << :go

        assert_instance_of(MCP::CancelledError, worker.join(2)&.value)
        assert_equal(1, interruptions)
        refute(swallowed_as_a_standard_error)
      end

      def test_a_thread_that_is_not_in_the_window_is_not_interrupted
        exchange = HTTP.const_get(:Exchange).new
        in_window = Queue.new
        release = Queue.new
        in_request = Queue.new
        work = Queue.new
        left = Queue.new
        after = Queue.new
        interrupted = nil
        reader = Thread.new do
          exchange.reading do
            in_window << :in_window
            release.pop
          end
        rescue MCP::CancelledError => e
          e
        end
        caller = Thread.new do
          begin
            exchange.request do
              in_request << :in_request
              work.pop
            rescue Exception => e
              interrupted = e
            end
          rescue MCP::CancelledError
            left << :cancelled
          end
          after.pop
          :not_interrupted
        rescue Exception => e
          e
        end
        Timeout.timeout(2) { in_window.pop }
        Timeout.timeout(2) { in_request.pop }
        exchange.abort(caller)
        work << :go

        assert_equal(:cancelled, Timeout.timeout(2) { left.pop })
        assert_nil(interrupted)

        after << :go

        assert_equal(:not_interrupted, caller.join(2)&.value)

        release << :go

        assert_instance_of(MCP::CancelledError, reader.join(2)&.value)
      end

      def test_a_request_that_has_ended_is_not_interrupted_while_another_thread_still_reads
        exchange = HTTP.const_get(:Exchange).new
        in_window = Queue.new
        release = Queue.new
        left = Queue.new
        after = Queue.new
        reader = Thread.new do
          exchange.reading do
            in_window << :in_window
            release.pop
          end
        rescue MCP::CancelledError => e
          e
        end
        caller = Thread.new do
          exchange.request { Timeout.timeout(2) { in_window.pop } }
          left << :left
          after.pop
          :not_interrupted
        rescue Exception => e
          e
        end
        Timeout.timeout(2) { left.pop }
        exchange.abort(caller)
        after << :go

        assert_equal(:not_interrupted, caller.join(2)&.value)

        release << :go

        assert_instance_of(MCP::CancelledError, reader.join(2)&.value)
      end

      def test_a_handler_run_outside_the_window_leaves_the_request_outside_it
        exchange = HTTP.const_get(:Exchange).new
        reached = Queue.new
        proceed = Queue.new
        interrupted = nil
        worker = Thread.new do
          exchange.request do
            exchange.answering { nil }
            begin
              Thread.handle_interrupt(Exception => :immediate) do
                reached << :reached
                proceed.pop
              end
            rescue Exception => e
              interrupted = e
            end
          end
        rescue MCP::CancelledError
          :cancelled
        end
        Timeout.timeout(2) { reached.pop }
        exchange.abort(worker)
        proceed << :go

        assert_equal(:cancelled, worker.join(2)&.value)
        assert_nil(interrupted)
      end

      def test_a_legacy_request_is_left_to_the_cancel_notification
        post = stub_request(:post, url).to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { jsonrpc: "2.0", id: "test_id", result: {} }.to_json,
        )
        request = { jsonrpc: "2.0", id: "test_id", method: "tools/list" }
        contexts = []
        middleware = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            contexts << env.request.context
            @app.call(env)
          end
        end
        transport = HTTP.new(url: url) { |faraday| faraday.use(middleware) }

        response = transport.send_request(request: request) do
          refute(transport.abort_cancelled_request(request_id: "test_id", thread: Thread.main))
        end

        assert_equal({}, response["result"])
        assert_requested(post)
        assert_equal([nil], contexts)
      end

      private

      def with_cancellable_server
        require "puma"
        require "puma/server"

        WebMock.disable!
        started = Queue.new
        cancelled = Queue.new
        release = Queue.new
        methods = Queue.new
        server = MCP::Server.new(name: "test", version: "1.0")
        server.define_tool(name: "slow", input_schema: { type: "object" }) do |server_context:, **|
          server_context.cancellation.on_cancel { |reason| cancelled << reason }
          started << :slow
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          sleep(0.01) until server_context.cancelled? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          MCP::Tool::Response.new([{ type: "text", text: "slow" }])
        end
        server.define_tool(name: "steady", input_schema: { type: "object" }) do |**|
          started << :steady
          Timeout.timeout(5) { release.pop }

          MCP::Tool::Response.new([{ type: "text", text: "steady" }])
        end
        server_transport = MCP::Server::Transports::StreamableHTTPTransport.new(
          server,
          stateless: true,
          stream_request_notifications: true,
          listen_keepalive_interval: 0.05,
        )
        app = lambda do |env|
          methods << env["HTTP_MCP_METHOD"].to_s
          server_transport.call(env)
        end
        puma = Puma::Server.new(app, nil, { log_writer: Puma::LogWriter.null })
        port = puma.add_tcp_listener("127.0.0.1", 0).addr[1]
        puma.run

        yield "http://127.0.0.1:#{port}/", started, cancelled, release, methods
      ensure
        release << :go
        puma&.stop(true)
        WebMock.enable!
      end

      def requests_being_read(existing)
        (Thread.list - existing).count do |thread|
          thread.backtrace&.any? { |line| line.include?("client/http.rb") && line.include?("send_request") }
        end
      end

      def initialize_session
        stub_request(:post, url)
          .to_return(
            status: 200,
            headers: {
              "Content-Type" => "application/json",
              "Mcp-Session-Id" => "session-abc",
            },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )

        client.send_request(request: { jsonrpc: "2.0", id: "1", method: "initialize" })
      end

      def stub_initialize
        stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "initialize" }
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session-abc" },
            body: { jsonrpc: "2.0", result: { protocolVersion: "2025-11-25" } }.to_json,
          )
      end

      def stub_notification
        stub_request(:post, url)
          .with { |req| JSON.parse(req.body)["method"] == "notifications/initialized" }
          .to_return(status: 202, body: "")
      end

      def stub_event_stream_parser_unavailable
        HTTP.any_instance.stubs(:require).with("faraday").returns(true)
        HTTP.any_instance.stubs(:require).with("event_stream_parser").raises(LoadError, "cannot load event_stream_parser")
        HTTP.const_get(:SSEStream).any_instance.stubs(:require).with("event_stream_parser")
          .raises(LoadError, "cannot load event_stream_parser")
        EventStreamParser::Parser.expects(:new).never
      end

      def stub_discover
        stub_request(:post, url).with do |req|
          JSON.parse(req.body)["method"] == "server/discover"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            jsonrpc: "2.0",
            result: {
              supportedVersions: ["2026-07-28"],
              capabilities: { tools: {} },
              _meta: { "io.modelcontextprotocol/serverInfo": { name: "test-server", version: "1.0" } },
              ttlMs: 0,
              cacheScope: "private",
            },
          }.to_json,
        )
      end

      def stub_discover_that_is_not_json_rpc_2_0
        stub_request(:post, url).with do |req|
          JSON.parse(req.body)["method"] == "server/discover"
        end.to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { result: { supportedVersions: ["2026-07-28"], capabilities: {}, ttlMs: 0, cacheScope: "private" } }.to_json,
        )
      end

      def stub_request(method, url)
        WebMock.stub_request(method, url)
      end

      # Polls until the block is truthy; the listener runs on a background
      # thread, so its requests are observed asynchronously.
      def wait_until(timeout: 5)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        until yield
          flunk("Timed out waiting for condition") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          sleep(0.01)
        end
      end

      def requested?(stub)
        WebMock::RequestRegistry.instance.times_executed(stub.request_pattern).positive?
      end

      # Serves each listener GET over a real loopback socket with the next entry in `streams`
      # (repeating the last one), closing the socket afterward so truncated streams trigger
      # real adapter disconnects. `answer_status` is the status sent for the client's
      # answers to server requests.
      def with_listener_streams(*streams, answer_status: "202 Accepted")
        require "socket"

        WebMock.disable!
        server = TCPServer.new("127.0.0.1", 0)
        opened = []
        acceptor = Thread.new do
          loop do
            socket = server.accept
            begin
              request_line = socket.gets
              next unless request_line

              headers = {}
              while (line = socket.gets) && line != "\r\n"
                name, value = line.split(": ", 2)
                headers[name.downcase] = value&.strip
              end
              content_length = headers["content-length"].to_i
              body = content_length.positive? ? socket.read(content_length) : ""

              if request_line.start_with?("GET")
                stream = streams[opened.size] || streams.last
                opened << request_line
                stream.call(socket)
              elsif request_line.start_with?("POST")
                parsed = JSON.parse(body)
                if parsed["method"] == "initialize"
                  payload = {
                    jsonrpc: "2.0",
                    id: parsed["id"],
                    result: { protocolVersion: "2025-11-25", capabilities: {}, serverInfo: { name: "s", version: "1" } },
                  }.to_json
                  socket.write(
                    "HTTP/1.1 200 OK\r\n" \
                      "Content-Type: application/json\r\n" \
                      "Mcp-Session-Id: listener-session\r\n" \
                      "Content-Length: #{payload.bytesize}\r\n" \
                      "Connection: close\r\n\r\n#{payload}",
                  )
                else
                  status = parsed.key?("method") ? "202 Accepted" : answer_status
                  socket.write("HTTP/1.1 #{status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                end
              elsif request_line.start_with?("DELETE")
                socket.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
              end
            rescue IOError, SystemCallError
              nil
            ensure
              socket.close unless socket.closed?
            end
          end
        rescue IOError, SystemCallError
          nil
        end

        listener_client = HTTP.new(url: "http://127.0.0.1:#{server.addr[1]}/mcp")
        listener_client.stubs(:sleep)
        listener_client.connect
        listener_client.on_server_request("elicitation/create") { { action: "decline" } }
        yield listener_client, opened
      ensure
        listener_client&.close
        acceptor&.kill
        acceptor&.join(1)
        server&.close unless server&.closed?
        WebMock.enable!
      end

      # Builds an `HTTP` client over the Faraday test adapter for the SEP-2243 mirroring tests:
      # the stub serves `server/discover` (so `connect(mode: :modern)` works), answers `tools/list`
      # with `tools` (an Array, or a Proc returning the listing per request), and captures
      # the request headers of any other POST via `on_call`.
      def mcp_param_test_client(tools:, on_call:)
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do |env|
            case JSON.parse(env.request_body)["method"]
            when "server/discover"
              discover = { supportedVersions: ["2026-07-28"], capabilities: { tools: {} }, ttlMs: 0, cacheScope: "private" }
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: discover }.to_json]
            when "tools/list"
              listing = tools.respond_to?(:call) ? tools.call : tools
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: { tools: listing } }.to_json]
            else
              on_call.call(env.request_headers)
              [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", result: { content: [] } }.to_json]
            end
          end
        end
        HTTP.new(url: url) { |faraday| faraday.adapter(:test, stubs) }
      end

      def mcp_param_annotated_tool
        {
          name: "test_custom_headers",
          inputSchema: {
            type: "object",
            properties: {
              region: { type: "string", "x-mcp-header": "Region" },
              priority: { type: "integer", "x-mcp-header": "Priority" },
              non_ascii_val: { type: "string", "x-mcp-header": "NonAsciiVal" },
              null_val: { type: "string", "x-mcp-header": "NullVal" },
            },
          },
        }
      end

      def url
        "http://example.com"
      end

      def assert_no_error_in_the_chain_shows(secret, error)
        errors = [error]
        errors.each do |current|
          [:cause, :original_error, :wrapped_exception].each do |reader|
            linked = current.public_send(reader) if current.respond_to?(reader)
            errors << linked if linked && errors.none? { |seen| seen.equal?(linked) }
          end
        end

        errors.each do |shown|
          [shown.message, shown.inspect, shown.full_message(highlight: false)].each do |text|
            refute_includes(text, secret)
          end
          refute_includes(shown.response.inspect, secret) if shown.respond_to?(:response)
        end
      end

      def client
        @client ||= HTTP.new(url: url)
      end

      # The SEP-1699 reconnection exchange: a `tools/call` whose SSE stream carries a priming event
      # and the given `retry:` before closing, and a GET that replays the result for `Last-Event-ID`.
      def reconnection_request
        {
          jsonrpc: "2.0",
          id: "test_id",
          method: "tools/call",
          params: { name: "test_reconnection", arguments: {} },
        }
      end

      def stub_reconnection_with_retry(retry_ms)
        stub_request(:post, url).with(
          body: reconnection_request.to_json,
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: "id: event-1\nretry: #{retry_ms}\ndata:\n\n",
        )

        stub_request(:get, url).with(
          headers: { "Last-Event-ID" => "event-1" },
        ).to_return(
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: %(data: {"jsonrpc":"2.0","id":"test_id","result":{"content":[]}}\n\n),
        )
      end

      def resumed_result
        {
          status: 200,
          headers: { "Content-Type" => "text/event-stream" },
          body: %(data: {"jsonrpc":"2.0","id":"test_id","result":{"content":[]}}\n\n),
        }
      end

      # A client whose tool calls receive `events` and then fail with `error`, as they do when the connection drops while
      # the stream is read, and the list of those calls. Its other requests go to WebMock.
      def client_dropping_calls(events, error)
        calls = []
        middleware = Class.new(Faraday::Middleware) do
          define_method(:call) do |env|
            next super(env) unless env.method == :post && JSON.parse(env.body)["method"] == "tools/call"

            calls << env.body
            env.status = 200
            env.response_headers = Faraday::Utils::Headers.new("Content-Type" => "text/event-stream")
            env.request.on_data.call(events, events.bytesize, env)
            raise error
          end
        end
        dropping_client = HTTP.new(url: url) { |faraday| faraday.use(middleware) }
        dropping_client.stubs(:sleep)

        [dropping_client, calls]
      end
    end
  end
end
