# frozen_string_literal: true

require "digest"
require "json"

module MCP
  class ServerCard
    # Rack middleware that serves a Server Card at one path, with the media type, the CORS headers and the caching
    # headers the extension asks of a hosted card, and passes a request for any other path down the stack.
    #
    # MCP reserves `<streamable-http-url>/server-card` as the recommended location, so for a transport mounted
    # at `/mcp` the path is `/mcp/server-card`. Use it at the top of the stack, above the mount and above any bearer
    # enforcement: a card is public, and it is what a client reads before it connects. `path` is compared with
    # the `PATH_INFO` the middleware sees, so inside a `map` block it is relative to that mount.
    #
    #   use MCP::ServerCard::Middleware, card, path: "/mcp/server-card"
    #   map("/mcp") { run(transport) }
    #
    # Give a block in place of the card to build it on every `GET` and `HEAD` for it, for a card whose contents follow a server
    # that is changed after it is built:
    #
    #   use(MCP::ServerCard::Middleware, path: "/mcp/server-card") do
    #     MCP::ServerCard.from_server(server, name: "com.example/weather", url: "https://mcp.example.com/mcp")
    #   end
    #
    # The response carries an `ETag` derived from the document, and a request whose `If-None-Match` names it
    # is answered `304 Not Modified`.
    class Middleware
      ALLOWED_METHODS = "GET, HEAD, OPTIONS"
      DEFAULT_MAX_AGE = 3600
      CORS_HEADERS = {
        "access-control-allow-origin" => "*",
        "access-control-allow-methods" => ALLOWED_METHODS,
        "access-control-allow-headers" => "Content-Type, If-None-Match",
        "access-control-expose-headers" => "ETag",
      }.freeze
      private_constant :ALLOWED_METHODS, :CORS_HEADERS

      # @param app [#call] the rest of the Rack stack
      # @param card [ServerCard, nil] the card to serve; omit it and give a block that returns the card of the moment
      # @param path [String] the exact path the card is served at
      # @param max_age [Integer] seconds a cache may reuse the card without asking again (`Cache-Control: max-age`)
      def initialize(app, card = nil, path:, max_age: DEFAULT_MAX_AGE, &block)
        raise ArgumentError, "pass either a card or a block, not both" if card && block
        raise ArgumentError, "a card or a block is required" unless card || block
        raise ArgumentError, "card must be an MCP::ServerCard (got #{card.class})" unless card.nil? || card.is_a?(ServerCard)
        raise ArgumentError, "path must be a String starting with / (got #{path.inspect})" unless path.is_a?(String) && path.start_with?("/")
        raise ArgumentError, "max_age must be a non-negative Integer (got #{max_age.inspect})" unless max_age.is_a?(Integer) && max_age >= 0

        @app = app
        @path = path
        @cache_control = "public, max-age=#{max_age}"
        @card_provider = block
        @document = document_for(card) if card
      end

      def call(env)
        return @app.call(env) unless env["PATH_INFO"] == @path

        case env["REQUEST_METHOD"]
        when "GET"
          card_response(env)
        when "HEAD"
          card_response(env, head: true)
        when "OPTIONS"
          preflight_response
        else
          method_not_allowed_response
        end
      end

      private

      def document_for(card)
        raise TypeError, "the Server Card block must return an MCP::ServerCard (got #{card.class})" unless card.is_a?(ServerCard)

        json = card.to_json

        [json, %("#{Digest::SHA256.hexdigest(json)}")].freeze
      end

      def card_response(env, head: false)
        json, etag = @document || document_for(@card_provider.call)
        headers = CORS_HEADERS.merge("cache-control" => @cache_control, "etag" => etag)
        return [304, headers, []] if not_modified?(env["HTTP_IF_NONE_MATCH"], etag)

        headers["content-type"] = MEDIA_TYPE
        headers["content-length"] = json.bytesize.to_s

        [200, headers, head ? [] : [json]]
      end

      # `If-None-Match` compares weakly (RFC 9110 Section 13.1.2): a `W/` prefix is ignored, and `*` matches
      # any current representation.
      def not_modified?(if_none_match, etag)
        return false if if_none_match.nil?

        if_none_match.split(",").any? do |candidate|
          candidate = candidate.strip

          candidate == "*" || candidate.delete_prefix("W/") == etag
        end
      end

      def preflight_response
        [204, CORS_HEADERS.dup, []]
      end

      def method_not_allowed_response
        headers = CORS_HEADERS.merge("content-type" => "application/json", "allow" => ALLOWED_METHODS)

        [405, headers, [{ error: "method_not_allowed" }.to_json]]
      end
    end
  end
end
