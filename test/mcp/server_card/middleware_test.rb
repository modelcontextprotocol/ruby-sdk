# frozen_string_literal: true

require "test_helper"
require "rack"

module MCP
  class ServerCard
    class MiddlewareTest < ActiveSupport::TestCase
      PATH = "/mcp/server-card"

      setup do
        @card = ServerCard.new(
          name: "com.example/weather",
          version: "1.0.0",
          description: "Weather forecasts and alerts",
          remotes: [{ url: "https://mcp.example.com/mcp" }],
        )
        @downstream = ->(env) { [200, { "content-type" => "text/plain" }, ["downstream #{env["PATH_INFO"]}"]] }
        @middleware = Middleware.new(@downstream, @card, path: PATH)
      end

      test "serves the card with its media type, an ETag, caching and CORS headers" do
        status, headers, body = request("GET", PATH)

        assert_equal 200, status
        assert_equal ServerCard::MEDIA_TYPE, headers["content-type"]
        assert_equal "public, max-age=3600", headers["cache-control"]
        assert_equal "*", headers["access-control-allow-origin"]
        assert_equal "GET, HEAD, OPTIONS", headers["access-control-allow-methods"]
        assert_equal "Content-Type, If-None-Match", headers["access-control-allow-headers"]
        assert_equal "ETag", headers["access-control-expose-headers"]
        assert_match(/\A"[0-9a-f]{64}"\z/, headers["etag"])
        assert_equal @card.to_json, body.join
        assert_equal body.join.bytesize.to_s, headers["content-length"]
        assert_equal headers.keys, headers.keys.map(&:downcase)
      end

      test "answers HEAD with the headers of the card and no body" do
        status, headers, body = request("HEAD", PATH)

        assert_equal 200, status
        assert_equal ServerCard::MEDIA_TYPE, headers["content-type"]
        assert_equal @card.to_json.bytesize.to_s, headers["content-length"]
        assert_empty body
      end

      test "answers 304 when If-None-Match names the current ETag" do
        etag = request("GET", PATH)[1]["etag"]

        [etag, "W/#{etag}", "\"other\", #{etag}", "*"].each do |if_none_match|
          status, headers, body = request("GET", PATH, "HTTP_IF_NONE_MATCH" => if_none_match)

          assert_equal 304, status, if_none_match
          assert_equal etag, headers["etag"]
          assert_equal "public, max-age=3600", headers["cache-control"]
          assert_equal "*", headers["access-control-allow-origin"]
          assert_equal "Content-Type, If-None-Match", headers["access-control-allow-headers"]
          refute headers.key?("content-type")
          assert_empty body
        end
      end

      test "serves the card again when If-None-Match names another ETag" do
        status, _headers, body = request("GET", PATH, "HTTP_IF_NONE_MATCH" => "\"stale\"")

        assert_equal 200, status
        assert_equal @card.to_json, body.join
      end

      test "answers a preflight with the methods and headers a browser-based client needs" do
        status, headers, body = request("OPTIONS", PATH)

        assert_equal 204, status
        assert_equal "*", headers["access-control-allow-origin"]
        assert_equal "GET, HEAD, OPTIONS", headers["access-control-allow-methods"]
        assert_equal "Content-Type, If-None-Match", headers["access-control-allow-headers"]
        assert_equal "ETag", headers["access-control-expose-headers"]
        assert_empty body
      end

      test "refuses other methods at the path of the card" do
        ["POST", "PUT", "DELETE"].each do |method|
          status, headers, _body = request(method, PATH)

          assert_equal 405, status, method
          assert_equal "GET, HEAD, OPTIONS", headers["allow"]
          assert_equal "*", headers["access-control-allow-origin"]
        end
      end

      test "passes every other path down the stack" do
        ["/mcp", "/mcp/server-card/", "/mcp/server-card/extra", "/server-card", "/"].each do |path|
          status, _headers, body = request("GET", path)

          assert_equal 200, status
          assert_equal "downstream #{path}", body.join
        end
      end

      test "builds the card on every request when given a block" do
        server = Server.new(name: "weather_server", version: "1.0.0", description: "Weather")
        middleware = Middleware.new(@downstream, path: PATH) do
          ServerCard.from_server(server, name: "com.example/weather", url: "https://mcp.example.com/mcp")
        end

        first = middleware.call(Rack::MockRequest.env_for(PATH))
        server.version = "1.1.0"
        second = middleware.call(Rack::MockRequest.env_for(PATH))
        revalidated = middleware.call(Rack::MockRequest.env_for(PATH, "HTTP_IF_NONE_MATCH" => first[1]["etag"]))

        assert_equal "1.0.0", JSON.parse(first[2].join)["version"]
        assert_equal "1.1.0", JSON.parse(second[2].join)["version"]
        refute_equal first[1]["etag"], second[1]["etag"]
        assert_equal 200, revalidated[0]
      end

      test "raises when the block returns something other than a card" do
        middleware = Middleware.new(@downstream, path: PATH) { { name: "com.example/weather" } }

        assert_raises(TypeError) { middleware.call(Rack::MockRequest.env_for(PATH)) }
      end

      test "takes a max_age for Cache-Control" do
        middleware = Middleware.new(@downstream, @card, path: PATH, max_age: 0)

        assert_equal "public, max-age=0", middleware.call(Rack::MockRequest.env_for(PATH))[1]["cache-control"]
      end

      test "validates its arguments" do
        assert_raises(ArgumentError) { Middleware.new(@downstream, path: PATH) }
        assert_raises(ArgumentError) { Middleware.new(@downstream, @card, path: PATH) { @card } }
        assert_raises(ArgumentError) { Middleware.new(@downstream, @card.to_h, path: PATH) }
        assert_raises(ArgumentError) { Middleware.new(@downstream, @card, path: "mcp/server-card") }
        assert_raises(ArgumentError) { Middleware.new(@downstream, @card, path: PATH, max_age: -1) }
        assert_raises(ArgumentError) { Middleware.new(@downstream, @card, path: PATH, max_age: "3600") }
      end

      test "serves the card above a mounted transport through Rack::Builder" do
        card = @card
        transport = Server::Transports::StreamableHTTPTransport.new(Server.new(name: "weather_server"))
        app = Rack::Builder.app do
          use(Middleware, card, path: PATH)
          map("/mcp") { run(transport) }
        end

        status, headers, body = app.call(Rack::MockRequest.env_for(PATH))

        assert_equal 200, status
        assert_equal ServerCard::MEDIA_TYPE, headers["content-type"]
        assert_equal "com.example/weather", JSON.parse(body.join)["name"]
      ensure
        transport&.close
      end

      private

      def request(method, path, env = {})
        @middleware.call(Rack::MockRequest.env_for(path, { method: method }.merge(env)))
      end
    end
  end
end
