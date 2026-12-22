# frozen_string_literal: true

require "net/http"

module MCP
  module Experimental
    module ServerCard
      # Public metadata discovery. No credentials from an MCP client are sent.
      class Discovery
        MAX_REDIRECTS = 3
        MAX_BYTES = 1024 * 1024
        MAX_CATALOG_ENTRIES = 100
        REDIRECT_STATUSES = [301, 302, 303, 307, 308].freeze

        class FetchError < StandardError; end

        Result = Struct.new(:document, :url, :etag, :cache_control, :not_modified, keyword_init: true)

        def initialize(allow_insecure_localhost: false)
          @allow_insecure_localhost = allow_insecure_localhost
        end

        def catalog_url(url)
          uri = http_uri(url)
          uri.path = CATALOG_PATH
          uri.query = nil
          uri.to_s
        end

        def fetch_catalog(url, etag: nil)
          fetch(url, CATALOG_MEDIA_TYPE, etag: etag) { |document| validate_catalog(document) }
        end

        # Per-remote `extensionsInfo` is kept only when the card is fetched over HTTPS from
        # the origin of `server_url` (the MCP server being connected to) with no hop leaving it.
        def fetch_card(url, server_url:, etag: nil)
          server_uri = http_uri(server_url)
          server_origin = origin(server_uri) if server_uri.scheme == "https"
          fetch(url, MEDIA_TYPE, etag: etag, trusted_origin: server_origin) do |document, trusted_origin|
            filter_extensions(ServerCard.validate(document), trusted_origin)
          end
        end

        def discover(url)
          catalog = fetch_catalog(catalog_url(url))
          catalog.document.fetch("entries").filter_map do |entry|
            next unless entry["type"] == MEDIA_TYPE

            if entry.key?("url")
              fetch_card(URI.join(catalog.url, entry.fetch("url")).to_s, server_url: url).document
            else
              entry.fetch("data")
            end
          end
        end

        private

        def fetch(url, media_type, etag:, trusted_origin: nil)
          uri = http_uri(url)
          trusted_origin = nil unless uri.scheme == "https" && trusted_origin == origin(uri)

          (MAX_REDIRECTS + 1).times do
            response, body = get(uri, media_type, etag)
            status = response.code.to_i
            if REDIRECT_STATUSES.include?(status)
              location = response["location"]
              raise FetchError, "Discovery redirect is missing a Location header" if !location || location.empty?

              uri = http_uri(URI.join(uri.to_s, location).to_s)
              trusted_origin = nil unless trusted_origin == origin(uri)
              etag = nil
              next
            end

            not_modified = status == 304 && !etag.nil?
            unless not_modified || status == 200
              raise FetchError, "Discovery endpoint returned HTTP #{status}"
            end

            document = yield(parse_document(body, response, media_type), trusted_origin) unless not_modified
            return Result.new(document: document, url: uri.to_s, etag: response["etag"] || (etag if not_modified),
              cache_control: response["cache-control"], not_modified: not_modified)
          end

          raise FetchError, "Discovery endpoint exceeded the redirect limit"
        end

        def get(uri, media_type, etag)
          headers = { "Accept" => "#{media_type}, application/json" }
          headers["If-None-Match"] = etag if etag
          body = +""
          response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 5) do |http|
            http.request(Net::HTTP::Get.new(uri.request_uri, headers)) do |reply|
              reply.read_body do |chunk|
                if body.bytesize + chunk.bytesize > MAX_BYTES
                  raise FetchError, "Discovery response exceeds #{MAX_BYTES} bytes"
                end

                body << chunk
              end
            end
          end
          [response, body]
        end

        def parse_document(body, response, media_type)
          content_type = response["content-type"].to_s.split(";", 2).first.to_s.strip.downcase
          unless [media_type, "application/json"].include?(content_type)
            raise FetchError, "Unexpected discovery Content-Type: #{content_type.inspect}"
          end

          JSON.parse(body)
        rescue JSON::ParserError
          raise InvalidDocument, "Discovery response is not valid JSON"
        end

        def validate_catalog(document)
          unless document.is_a?(Hash) && document["specVersion"] == "1.0" && document["entries"].is_a?(Array) &&
              document["entries"].size <= MAX_CATALOG_ENTRIES
            raise InvalidDocument, "Invalid AI Catalog version or entries"
          end

          document["entries"].each do |entry|
            unless entry.is_a?(Hash) && nonempty_string?(entry["type"]) && nonempty_string?(entry["identifier"]) &&
                (entry.key?("url") ^ entry.key?("data")) && (!entry.key?("url") || nonempty_string?(entry["url"]))
              raise InvalidDocument, "AI Catalog entries require type, identifier, and exactly one of url or data"
            end

            if entry["type"] == MEDIA_TYPE && entry.key?("data")
              entry["data"] = filter_extensions(ServerCard.validate(entry.fetch("data")), nil)
            end
          end
          document
        end

        def nonempty_string?(value)
          value.is_a?(String) && !value.strip.empty?
        end

        def filter_extensions(card, trusted_origin)
          card.fetch("remotes", []).each do |remote|
            remote.delete("extensionsInfo") unless trusted_origin && same_origin?(remote.fetch("url"), trusted_origin)
          end
          card
        end

        def same_origin?(url, trusted_origin)
          origin(http_uri(url)) == trusted_origin
        rescue ArgumentError, URI::InvalidURIError
          # A templated or malformed URL cannot establish an origin.
          false
        end

        def origin(uri)
          [uri.scheme, uri.hostname.downcase, uri.port]
        end

        def http_uri(url)
          ServerCard.http_uri(url, allow_insecure_localhost: @allow_insecure_localhost)
        end
      end
    end
  end
end
