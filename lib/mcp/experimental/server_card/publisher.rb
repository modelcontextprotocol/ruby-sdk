# frozen_string_literal: true

require "digest"

module MCP
  module Experimental
    module ServerCard
      # Publishes one static card and its site-wide AI Catalog entry.
      class Publisher
        CORS_HEADERS = {
          "access-control-allow-origin" => "*",
          "access-control-allow-methods" => "GET",
          "access-control-allow-headers" => "Content-Type, If-None-Match",
          "access-control-expose-headers" => "ETag",
        }.freeze

        attr_reader :card_path

        def initialize(card:, endpoint:, identifier:, allow_insecure_localhost: false)
          endpoint = ServerCard.http_uri(endpoint, allow_insecure_localhost: allow_insecure_localhost)
          raise ArgumentError, "The publish endpoint must not contain a query" if endpoint.query
          unless identifier.is_a?(String) && !identifier.strip.empty?
            raise ArgumentError, "The AI Catalog identifier must be a non-empty string"
          end

          endpoint.path = "#{endpoint.path.sub(%r{/\z}, "")}/server-card"
          @card_path = endpoint.path.freeze
          @documents = {
            @card_path => representation(ServerCard.validate(card), MEDIA_TYPE),
            CATALOG_PATH => representation({
              "specVersion" => "1.0",
              "entries" => [{ "identifier" => identifier, "type" => MEDIA_TYPE, "url" => endpoint.to_s }],
            }, CATALOG_MEDIA_TYPE),
          }.freeze
        end

        def handles?(path)
          @documents.key?(path)
        end

        def respond(request)
          body, headers = @documents.fetch(request.path)
          case request.request_method
          when "OPTIONS"
            [204, CORS_HEADERS.dup, []]
          when "GET"
            if matches?(request.get_header("HTTP_IF_NONE_MATCH"), headers.fetch("etag"))
              [304, headers.reject { |key, _| key == "content-type" }, []]
            else
              [200, headers.dup, [body]]
            end
          else
            [405, CORS_HEADERS.merge("allow" => "GET, OPTIONS"), []]
          end
        end

        private

        def representation(document, media_type)
          body = JSON.generate(document).freeze
          etag = %("#{Digest::SHA256.hexdigest(body)}")
          headers = CORS_HEADERS.merge(
            "content-type" => media_type,
            "cache-control" => "public, max-age=3600",
            "etag" => etag.freeze,
          ).freeze
          [body, headers]
        end

        def matches?(header, etag)
          return false unless header

          value = header.b.strip
          value == "*" || value.scan(/(?:\A|,)[ \t]*(?:W\/)?("[\x21\x23-\x7E\x80-\xFF]*")[ \t]*(?=,|\z)/n).flatten.include?(etag)
        end
      end
    end
  end
end
