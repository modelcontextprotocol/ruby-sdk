# frozen_string_literal: true

require "test_helper"
require "rack/mock"
require "rack/urlmap"
require "webmock/minitest"

module MCP
  module Experimental
    class ServerCardTest < ActiveSupport::TestCase
      ENDPOINT = "https://example.com/mcp"
      CARD_URL = "#{ENDPOINT}/server-card"
      CATALOG_URL = "https://example.com#{ServerCard::CATALOG_PATH}"
      IDENTIFIER = "urn:air:example.com:mcp:weather"
      EXTENSIONS = { "com.example/events" => { "region" => "example" } }.freeze

      def card(**fields)
        ServerCard.build(name: "com.example/weather", description: "Reports weather", version: "1.2.3", **fields)
      end

      def publisher
        ServerCard::Publisher.new(card: card, endpoint: ENDPOINT, identifier: IDENTIFIER)
      end

      def remote(url = ENDPOINT)
        { type: "streamable-http", url: url, extensionsInfo: EXTENSIONS }
      end

      def entry(**fields)
        { identifier: IDENTIFIER, type: ServerCard::MEDIA_TYPE, **fields }
      end

      def catalog_json(*entries)
        JSON.generate(specVersion: "1.0", entries: entries)
      end

      def stub_card(url, *remotes)
        stub_request(:get, url).with(headers: { "Accept" => "#{ServerCard::MEDIA_TYPE}, application/json" }).to_return(
          headers: { "Content-Type" => ServerCard::MEDIA_TYPE },
          body: JSON.generate(card(remotes: remotes)),
        )
      end

      test "validates the v1 card and rejects non-remote transport declarations" do
        assert_equal ServerCard::SCHEMA_URI, card.fetch("$schema")
        assert_raises(ServerCard::InvalidDocument) { ServerCard.validate(card.reject { |key, _| key == "$schema" }) }
        assert_raises(ServerCard::InvalidDocument) { ServerCard.validate(card.merge("version" => "1.2.x")) }
        assert_raises(ServerCard::InvalidDocument) { card(packages: []) }
        assert_raises(ServerCard::InvalidDocument) { card(remotes: [{ type: "stdio", url: ENDPOINT }]) }
      end

      test "publishes the catalog and hosted card separately without requiring MCP credentials or an allowed Origin" do
        transport = Server::Transports::StreamableHTTPTransport.new(
          Server.new,
          server_card: publisher,
          allowed_hosts: ["example.com"],
          token_verifier: ->(*) { flunk("public discovery must not invoke bearer verification") },
        )
        request = Rack::MockRequest.new(Rack::URLMap.new("/mcp" => transport, ServerCard::CATALOG_PATH => transport))
        headers = { "HTTP_HOST" => "example.com", "HTTP_ORIGIN" => "https://elsewhere.example" }
        catalog = request.get(CATALOG_URL, headers)
        assert_equal ServerCard::CATALOG_MEDIA_TYPE, catalog.content_type
        assert_equal entry(url: CARD_URL).transform_keys(&:to_s), JSON.parse(catalog.body).fetch("entries").sole

        hosted = request.get(CARD_URL, headers)
        assert_equal 200, hosted.status
        assert_equal ServerCard::MEDIA_TYPE, hosted.content_type
        assert_equal card, JSON.parse(hosted.body)
        assert_equal "*", hosted["access-control-allow-origin"]
        assert_equal "ETag", hosted["access-control-expose-headers"]
        assert_equal "public, max-age=3600", hosted["cache-control"]
        assert_equal 403, request.get(CARD_URL, headers.merge("HTTP_HOST" => "other.example")).status

        preflight = request.options(CARD_URL, headers)
        assert_equal 204, preflight.status
        assert_equal "GET", preflight["access-control-allow-methods"]
        assert_equal "Content-Type, If-None-Match", preflight["access-control-allow-headers"]
      end

      test "supports weak and list validators on both discovery documents" do
        transport = Server::Transports::StreamableHTTPTransport.new(Server.new, server_card: publisher, allowed_hosts: ["example.com"])
        request = Rack::MockRequest.new(transport)
        [CATALOG_URL, CARD_URL].each do |url|
          headers = { "HTTP_HOST" => "example.com" }
          etag = request.get(url, headers)["etag"]
          assert_equal 200, request.get(url, headers.merge("HTTP_IF_NONE_MATCH" => '"old"')).status
          response = request.get(url, headers.merge("HTTP_IF_NONE_MATCH" => %("old,tag", W/#{etag})))
          assert_equal 304, response.status
          assert_empty response.body
          assert_equal etag, response["etag"]
        end
      end

      test "publication is disabled unless explicitly configured" do
        transport = Server::Transports::StreamableHTTPTransport.new(Server.new, allowed_hosts: ["example.com"])
        request = Rack::MockRequest.new(transport)
        response = request.get(CARD_URL, "HTTP_HOST" => "example.com", "HTTP_ACCEPT" => ServerCard::MEDIA_TYPE)
        assert_equal 406, response.status
        refute_equal ServerCard::MEDIA_TYPE, response.content_type
      end

      test "discovery drops inline, foreign-port and templated extension information" do
        stub_request(:get, CATALOG_URL).to_return(
          headers: { "Content-Type" => ServerCard::CATALOG_MEDIA_TYPE },
          body: catalog_json(entry(url: "/mcp/server-card"), entry(data: card(remotes: [remote]))),
        )
        stub_card(CARD_URL, remote, remote("https://example.com:8443/mcp"), remote("https://example.com/{path}"))
        hosted, inline = ServerCard::Discovery.new.discover("#{ENDPOINT}?ignored=1")

        same_origin, foreign_origin, template = hosted.fetch("remotes")
        assert_equal EXTENSIONS, same_origin.fetch("extensionsInfo")
        refute foreign_origin.key?("extensionsInfo")
        refute template.key?("extensionsInfo")
        refute inline.fetch("remotes").sole.key?("extensionsInfo")
      end

      test "same-origin redirects preserve trust but a cross-origin hop cannot regain it" do
        stub_request(:get, "https://example.com/card").to_return(status: 302, headers: { "Location" => CARD_URL })
        stub_request(:get, "https://example.com/redirect").to_return(status: 302, headers: { "Location" => "https://other.example/card" })
        stub_request(:get, "https://other.example/card").to_return(status: 302, headers: { "Location" => CARD_URL })
        stub_card(CARD_URL, remote)
        discovery = ServerCard::Discovery.new

        assert_equal EXTENSIONS, discovery.fetch_card("https://example.com/card").document.fetch("remotes").sole.fetch("extensionsInfo")
        refute discovery.fetch_card("https://example.com/redirect").document.fetch("remotes").sole.key?("extensionsInfo")
      end

      test "a card hosted on a different origin is not trusted for a remote" do
        foreign_card = "https://cards.example/mcp/server-card"
        stub_request(:get, CATALOG_URL).to_return(
          headers: { "Content-Type" => ServerCard::CATALOG_MEDIA_TYPE },
          body: catalog_json(entry(url: foreign_card)),
        )
        stub_card(foreign_card, remote)
        refute ServerCard::Discovery.new.discover(ENDPOINT).sole.fetch("remotes").sole.key?("extensionsInfo")
      end

      test "each remote is evaluated against its own origin" do
        stub_card(CARD_URL, remote("https://other.example/mcp"), remote, remote("http://example.com/mcp"), remote("https://api.example.com/mcp"))
        other, own, insecure, subdomain = ServerCard::Discovery.new.fetch_card(CARD_URL).document.fetch("remotes")
        refute other.key?("extensionsInfo")
        assert_equal EXTENSIONS, own.fetch("extensionsInfo")
        refute insecure.key?("extensionsInfo")
        refute subdomain.key?("extensionsInfo")
      end

      test "supports conditional client requests and does not forward validators on redirects" do
        etag = '"card-v1"'
        stub_request(:get, CARD_URL).with(headers: { "If-None-Match" => etag }).to_return(status: 304)
        discovery = ServerCard::Discovery.new
        result = discovery.fetch_card(CARD_URL, etag: etag)
        assert result.not_modified
        assert_nil result.document
        assert_equal etag, result.etag

        redirected = "https://other.example/card"
        stub_request(:get, CARD_URL).with(headers: { "If-None-Match" => '"old"' }).to_return(status: 302, headers: { "Location" => redirected })
        target = stub_card(redirected).with { |request| !request.headers.key?("If-None-Match") }
        refute discovery.fetch_card(CARD_URL, etag: '"old"').not_modified
        assert_requested target
      end

      test "rejects ambiguous catalog entries before requesting a card" do
        stub_request(:get, CATALOG_URL).to_return(
          headers: { "Content-Type" => ServerCard::CATALOG_MEDIA_TYPE },
          body: catalog_json(entry(url: CARD_URL, data: card)),
        )
        assert_raises(ServerCard::InvalidDocument) { ServerCard::Discovery.new.discover(ENDPOINT) }
      end

      test "requires HTTPS by default and never trusts extension information over loopback HTTP" do
        loopback_card = "http://localhost:9292/mcp/server-card"
        stub_card(loopback_card, remote("http://localhost:9292/mcp"))
        assert_raises(ArgumentError) { ServerCard::Discovery.new.fetch_card(loopback_card) }
        document = ServerCard::Discovery.new(allow_insecure_localhost: true).fetch_card(loopback_card).document
        refute document.fetch("remotes").sole.key?("extensionsInfo")
      end
    end
  end
end
