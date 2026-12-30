# frozen_string_literal: true

require "test_helper"
require "rack"

module MCP
  class Server
    module Transports
      # The Events extension (SEP-3415) over Streamable HTTP: the routing headers of `events/poll`.
      class StreamableHTTPEventsTest < ActiveSupport::TestCase
        setup do
          @server = Server.new(name: "test_server")
          @polled = []
          polled = @polled
          @server.define_event(
            name: "deploy.finished",
            description: "A deploy finished",
            input_schema: { properties: { region: { type: "string", "x-mcp-header": "Region" } } },
            authorize: proc { true },
          ) do |arguments, cursor, **|
            polled << [arguments, cursor]
            Events::Batch.new(cursor: "c1")
          end
          @transport = StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil)
        end

        teardown do
          @transport.close
        end

        test "events/list is served without an Mcp-Name header" do
          status, headers, body = post("events/list", {})

          assert_equal 200, status
          assert_equal "application/json", headers["content-type"]
          assert_equal ["deploy.finished"], JSON.parse(body[0]).dig("result", "events").map { |event| event["name"] }
        end

        test "events/poll is served when Mcp-Name names the event type" do
          status, _headers, body = post("events/poll", { name: "deploy.finished" }, { "HTTP_MCP_NAME" => "deploy.finished" })

          assert_equal 200, status
          assert_equal "c1", JSON.parse(body[0]).dig("result", "cursor")
          assert_equal [[{}, nil]], @polled
        end

        test "events/poll without Mcp-Name, or with another name, is a header mismatch" do
          [{}, { "HTTP_MCP_NAME" => "other" }].each do |headers|
            status, _headers, body = post("events/poll", { name: "deploy.finished" }, headers)

            assert_equal 400, status
            assert_equal ErrorCodes::HEADER_MISMATCH, JSON.parse(body[0]).dig("error", "code")
          end
          assert_empty @polled
        end

        test "an x-mcp-header argument has to agree with its Mcp-Param header" do
          name = { "HTTP_MCP_NAME" => "deploy.finished" }
          params = { name: "deploy.finished", arguments: { region: "us-west1" } }

          agreeing = post("events/poll", params, name.merge("HTTP_MCP_PARAM_REGION" => "us-west1"))
          disagreeing = post("events/poll", params, name.merge("HTTP_MCP_PARAM_REGION" => "us-east1"))
          missing = post("events/poll", params, name)

          assert_equal 200, agreeing[0]
          [disagreeing, missing].each do |status, _headers, body|
            assert_equal 400, status
            assert_equal ErrorCodes::HEADER_MISMATCH, JSON.parse(body[0]).dig("error", "code")
            refute_includes body[0], "us-west1"
          end
          assert_equal [[{ region: "us-west1" }, nil]], @polled
        end

        test "an unknown event type answers the same with and without Mcp-Param headers" do
          name = { "HTTP_MCP_NAME" => "nope" }

          plain = post("events/poll", { name: "nope" }, name)
          with_header = post("events/poll", { name: "nope" }, name.merge("HTTP_MCP_PARAM_REGION" => "x"))

          assert_equal plain, with_header
          assert_equal Events::ErrorCodes::NOT_FOUND, JSON.parse(plain[2][0]).dig("error", "code")
        end

        test "a server that serves no events answers events/poll as not found, not for its headers" do
          transport = StreamableHTTPTransport.new(Server.new(name: "plain"), listen_keepalive_interval: nil)

          status, _headers, body = post("events/poll", { name: "deploy.finished" }, {}, transport: transport)

          assert_equal 404, status
          assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, JSON.parse(body[0]).dig("error", "code")
        ensure
          transport.close
        end

        private

        def post(method, params, headers = {}, transport: @transport)
          meta = {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": { extensions: { Events::EXTENSION_ID => {} } },
          }
          env = {
            "REQUEST_METHOD" => "POST",
            "PATH_INFO" => "/",
            "HTTP_ACCEPT" => "application/json, text/event-stream",
            "CONTENT_TYPE" => "application/json",
            "HTTP_MCP_PROTOCOL_VERSION" => "2026-07-28",
            "HTTP_MCP_METHOD" => method,
            "rack.input" => StringIO.new({ jsonrpc: "2.0", id: 7, method: method, params: params.merge(_meta: meta) }.to_json),
          }.merge(headers)

          transport.handle_request(Rack::Request.new(env))
        end
      end
    end
  end
end
