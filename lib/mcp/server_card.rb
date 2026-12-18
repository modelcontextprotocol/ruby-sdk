# frozen_string_literal: true

require "json"
require "uri"

module MCP
  # A Server Card (SEP-2127, the Server Cards extension): a static, public metadata document that describes
  # a remote MCP server before a client connects to it. It carries the identity of the server (`name`, `version`,
  # `description`, and optionally `title`, `websiteUrl`, `repository`, `icons`) and, per remote endpoint,
  # the transport, the URL, the headers and variables a client has to supply, and the protocol versions served.
  # It deliberately lists no tools, resources, prompts, or capabilities: those are negotiated on the connection.
  #
  # The arguments are checked against the Server Card schema as the card is built; icons are checked
  # as `MCP::Icon` checks them, and `meta` is not looked into. A card is public by design and MUST NOT carry
  # credentials, so a URL that spells out userinfo and a secret input with a literal value are refused as well
  # (see `Remote`).
  #
  # Serve a card with `MCP::ServerCard::Middleware`.
  #
  # @example
  #   card = MCP::ServerCard.new(
  #     name: "com.example/weather",
  #     version: "1.0.2",
  #     description: "Weather forecasts and alerts",
  #     remotes: [{ type: "streamable-http", url: "https://mcp.example.com/mcp" }],
  #   )
  #
  # https://github.com/modelcontextprotocol/ext-server-card
  class ServerCard
    autoload :Middleware, "mcp/server_card/middleware"
    autoload :Remote, "mcp/server_card/remote"

    # The schema a card of this shape conforms to. Schema URLs are versioned by the `vN` segment, not by date.
    SCHEMA_URI = "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json"
    # The media type of a Server Card, in an HTTP response and in an AI Catalog entry.
    MEDIA_TYPE = "application/mcp-server-card+json"
    # The suffix MCP reserves under the Streamable HTTP URL of a server as the recommended location of its card.
    RESERVED_PATH_SUFFIX = "/server-card"

    NAME_PATTERN = %r{\A[a-zA-Z0-9.-]+/[a-zA-Z0-9._-]+\z}.freeze
    NAME_LENGTH = (3..200).freeze
    VERSION_MAX_LENGTH = 255
    TEXT_LENGTH = (1..100).freeze
    # The forms of a version range the schema names as refused (`^1.2.3`, `~1.2.3`, `>=1.2.3`, `1.x`, `1.*`),
    # and the two that join versions (`1.2.3 - 2.0.0`, `1.2.3 || 2.0.0`).
    VERSION_RANGE = /\A[\^~<>=]|(?:\A|\.)[xX*](?:\.|\z)|\s-\s|\|\|/.freeze
    REPOSITORY_KEYS = { "url" => :url, "source" => :source, "subfolder" => :subfolder, "id" => :id }.freeze
    private_constant :NAME_PATTERN, :NAME_LENGTH, :VERSION_MAX_LENGTH, :TEXT_LENGTH, :VERSION_RANGE, :REPOSITORY_KEYS

    attr_reader :name, :version, :description, :title, :website_url, :repository, :icons, :remotes, :meta

    class << self
      # Whether `value` is a String that JSON can carry: ASCII, or valid UTF-8.
      #
      # @api private
      def text?(value)
        value.is_a?(String) && (value.ascii_only? || (value.encoding == Encoding::UTF_8 && value.valid_encoding?))
      end

      # Builds the card of `server` from what the server reports about itself on a connection: `version`, `title`,
      # `description`, `website_url` and `icons` are read from it at the time of the call, so the card starts out
      # agreeing with the `serverInfo` of `server/discover`. Call it per request (pass it as the block of
      # `Middleware`) when those are assigned after the server is built.
      #
      # `name` is the reverse-DNS name of the card. It defaults to the `name` of the server, which the specification
      # asks not to contradict it; a server whose name is not in that form passes one.
      # `url` is the public URL of the Streamable HTTP endpoint. `supported_protocol_versions` defaults to
      # the versions `StreamableHTTPTransport` serves; `headers`, `variables` and `extensions_info` are those of `Remote`.
      # A `description` given here replaces the one of the server, which the card requires and limits to 100 characters.
      def from_server(
        server,
        url:,
        name: nil,
        description: nil,
        supported_protocol_versions: Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS,
        headers: nil,
        variables: nil,
        extensions_info: nil,
        repository: nil,
        meta: nil
      )
        if name.nil? && !(text?(server.name) && NAME_PATTERN.match?(server.name))
          raise ArgumentError,
            "the name of the server (#{server.name.inspect}) is not a reverse-DNS name with exactly one slash; " \
              "pass name:, such as \"com.example/weather\""
        end

        remote = Remote.new(
          type: Remote::STREAMABLE_HTTP,
          url: url,
          headers: headers,
          variables: variables,
          supported_protocol_versions: supported_protocol_versions,
          extensions_info: extensions_info,
        )

        new(
          name: name || server.name,
          version: server.version,
          description: description || server.description,
          title: server.title,
          website_url: server.website_url,
          repository: repository,
          icons: server.icons,
          remotes: [remote],
          meta: meta,
        )
      end
    end

    # @param name [String] reverse-DNS name with exactly one slash, such as `"com.example/weather"`
    # @param version [String] the version of the server; the common forms of a version range are refused
    # @param description [String] what the server does, in 1 to 100 characters
    # @param title [String, nil] display name, in 1 to 100 characters
    # @param website_url [String, nil] `http` or `https` URL of the homepage or documentation
    # @param repository [Hash, nil] `url:` and `source:` (such as `"github"`), optionally `subfolder:` and `id:`
    # @param icons [Array<MCP::Icon, Hash>, nil]
    # @param remotes [Array<Remote, Hash>, nil] the HTTP endpoints of the server
    # @param meta [Hash, nil] the `_meta` of the card, for namespaced vendor data
    def initialize(name:, version:, description:, title: nil, website_url: nil, repository: nil, icons: nil, remotes: nil, meta: nil)
      @name = checked_name(name)
      @version = checked_version(version)
      @description = checked_text(description, "description")
      @title = title.nil? ? nil : checked_text(title, "title")
      @website_url = website_url.nil? ? nil : checked_uri(website_url, "website_url")
      @repository = repository.nil? ? nil : checked_repository(repository)
      @icons = icons.nil? ? nil : Icon.from_list(icons).freeze
      @remotes = remotes.nil? ? nil : checked_remotes(remotes)
      @meta = meta.nil? ? nil : checked_meta(meta)
    end

    def to_h
      {
        "$schema": SCHEMA_URI,
        name: name,
        version: version,
        description: description,
        title: title,
        websiteUrl: website_url,
        repository: repository,
        icons: icons&.then { |list| list.empty? ? nil : list.map(&:to_h) },
        remotes: remotes&.map(&:to_h),
        _meta: meta,
      }.compact
    end

    def to_json(*args)
      to_h.to_json(*args)
    end

    private

    def checked_name(name)
      unless ServerCard.text?(name) && NAME_LENGTH.cover?(name.length) && NAME_PATTERN.match?(name)
        raise ArgumentError,
          "name must be a reverse-DNS name with exactly one slash, such as \"com.example/weather\" (got #{name.inspect})"
      end

      name.dup.freeze
    end

    def checked_version(version)
      unless ServerCard.text?(version) && !version.empty? && version.length <= VERSION_MAX_LENGTH
        raise ArgumentError, "version must be a String of 1 to #{VERSION_MAX_LENGTH} characters (got #{version.inspect})"
      end
      raise ArgumentError, "version must be one version, not a range (got #{version.inspect})" if VERSION_RANGE.match?(version)

      version.dup.freeze
    end

    def checked_text(text, label)
      unless ServerCard.text?(text) && TEXT_LENGTH.cover?(text.length)
        raise ArgumentError, "#{label} must be a String of #{TEXT_LENGTH.min} to #{TEXT_LENGTH.max} characters (got #{text.inspect})"
      end

      text.dup.freeze
    end

    # The schema asks for a URI of any scheme. A consumer renders these two as links, so only the schemes
    # of a web page are taken: `javascript:` and `data:` are URIs as well. Userinfo would publish a credential.
    def checked_uri(value, label)
      uri = ServerCard.text?(value) ? URI.parse(value) : nil
      unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?
        raise ArgumentError, "#{label} must be an http or https URL (got #{value.inspect})"
      end
      raise ArgumentError, "#{label} must not hold userinfo: a Server Card is public" if uri.userinfo

      value.dup.freeze
    rescue URI::InvalidURIError
      raise ArgumentError, "#{label} must be an http or https URL (got #{value.inspect})"
    end

    def checked_repository(repository)
      raise ArgumentError, "repository must be a Hash (got #{repository.class})" unless repository.is_a?(Hash)

      members = repository.each_with_object({}) do |(key, value), result|
        member = REPOSITORY_KEYS[key.to_s] if key.is_a?(Symbol) || key.is_a?(String)
        raise ArgumentError, "unknown repository key #{key.inspect}; expected one of #{REPOSITORY_KEYS.keys.join(", ")}" unless member
        raise ArgumentError, "repository has #{member} more than once (#{key.inspect})" if result.key?(member)
        raise ArgumentError, "repository #{member} must be a String of valid UTF-8 (got #{value.class})" unless ServerCard.text?(value)

        result[member] = value.dup.freeze
      end
      raise ArgumentError, "repository requires url and source" unless members.key?(:url) && members.key?(:source)

      checked_uri(members[:url], "repository url")
      members.freeze
    end

    def checked_remotes(remotes)
      raise ArgumentError, "remotes must be an Array (got #{remotes.class})" unless remotes.is_a?(Array)

      remotes.map { |remote| Remote.from(remote) }.freeze
    end

    def checked_meta(meta)
      unless meta.is_a?(Hash) && meta.each_key.all? { |key| key.is_a?(Symbol) || key.is_a?(String) }
        raise ArgumentError, "meta must be a Hash with Symbol or String keys (got #{meta.inspect})"
      end

      meta.dup.freeze
    end
  end
end
