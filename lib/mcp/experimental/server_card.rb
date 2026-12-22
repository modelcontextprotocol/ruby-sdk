# frozen_string_literal: true

require "json"
require "json_schemer"
require "uri"

module MCP
  module Experimental
    # Experimental SEP-2127 discovery. Card claims are advisory, not negotiated MCP capabilities.
    module ServerCard
      autoload :Publisher, "mcp/experimental/server_card/publisher"
      autoload :Discovery, "mcp/experimental/server_card/discovery"

      SCHEMA_URI = "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json"
      MEDIA_TYPE = "application/mcp-server-card+json"
      CATALOG_MEDIA_TYPE = "application/ai-catalog+json"
      CATALOG_PATH = "/.well-known/ai-catalog.json"
      SCHEMA = JSONSchemer.schema(JSON.parse(File.read(File.join(__dir__, "server_card", "schema.json"))))
      private_constant :SCHEMA

      class InvalidDocument < ArgumentError; end

      module_function

      def build(name:, description:, version:, **fields)
        validate(fields.merge("$schema" => SCHEMA_URI, name: name, description: description, version: version))
      end

      def validate(card)
        document = JSON.parse(JSON.generate(card))
        if document.is_a?(Hash) && document.key?("packages")
          raise InvalidDocument, "Server Cards describe remote transports only; packages are not supported"
        end

        if (error = SCHEMA.validate(document).first)
          raise InvalidDocument, "Invalid Server Card at #{error.fetch("data_pointer")}: #{error.fetch("error")}"
        end

        version = document.fetch("version").strip
        if version.empty? || version.match?(/\A[~^<>=*]|\A(?:\d+\.)*[xX*](?:\.[\dxX*]+)*\z|\s+-\s+|\|\|/)
          raise InvalidDocument, "Server Card version must be an exact version, not a range"
        end

        document
      end

      def http_uri(value, allow_insecure_localhost: false)
        uri = URI.parse(value)
        unless uri.is_a?(URI::HTTP) && uri.hostname && !uri.hostname.empty? && !uri.userinfo && !uri.fragment
          raise ArgumentError, "Expected an absolute HTTP(S) URL without credentials or a fragment"
        end

        if uri.scheme != "https" && !(allow_insecure_localhost && ["localhost", "127.0.0.1", "::1"].include?(uri.hostname.downcase))
          raise ArgumentError, "Server Card URLs require HTTPS outside opt-in loopback development"
        end

        uri
      end
    end
  end
end
