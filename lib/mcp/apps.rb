# frozen_string_literal: true

module MCP
  # Server-side helpers for the MCP Apps extension (SEP-1865, Extensions Track, Final):
  # interactive user interfaces delivered as `ui://` HTML template resources that hosts
  # render for tool results. The extension is negotiated per SEP-2133 through
  # `capabilities.extensions` on both sides; a server declares {EXTENSION_ID}, registers
  # UI templates as ordinary resources, and links tools to templates via `_meta`.
  #
  # Everything else defined by the extension (the sandboxed iframe, the `ui/*`
  # postMessage bridge methods, consent for UI-initiated calls) is HOST responsibility:
  # a server only ever receives ordinary `resources/read` and `tools/call` requests.
  #
  # Because the extension is optional, a UI-enabled tool MUST still return a meaningful
  # text-only result for clients that did not declare the capability;
  # use {Apps.client_supports?} to branch.
  #
  # @example Declaring an Apps-enabled server
  #   capabilities = MCP::Server::Capabilities.new
  #   capabilities.support_tools
  #   capabilities.support_resources
  #   capabilities.support_extensions(MCP::Apps.capability)
  #   server = MCP::Server.new(
  #     name: "weather_server",
  #     capabilities: capabilities,
  #     resources: [
  #       MCP::Apps.html_resource(
  #         uri: "ui://weather-server/dashboard",
  #         name: "weather_dashboard",
  #         html: "<!DOCTYPE html><html>...</html>",
  #         csp: { connect_domains: ["https://api.example.com"] },
  #       ),
  #     ],
  #   )
  #   server.define_tool(
  #     name: "get_weather",
  #     meta: MCP::Apps.tool_meta(resource_uri: "ui://weather-server/dashboard"),
  #   ) { |server_context:|
  #     ...
  #   }
  #
  # https://github.com/modelcontextprotocol/ext-apps/blob/main/specification/2026-01-26/apps.mdx
  module Apps
    # Reverse-DNS extension identifier (note: `/ui`, not `/apps`), shared wire vocabulary with
    # the reference `@modelcontextprotocol/ext-apps` package and the Python SDK's `Apps` extension.
    EXTENSION_ID = "io.modelcontextprotocol/ui"
    # UI template resources MUST use this parameterized MIME type.
    RESOURCE_MIME_TYPE = "text/html;profile=mcp-app"
    # UI template resource URIs MUST use this scheme.
    URI_SCHEME = "ui://"
    # Legacy flat `_meta` key linking a tool to its template; the canonical shape is
    # the nested `_meta.ui.resourceUri`. {Apps.tool_meta} can emit both.
    RESOURCE_URI_META_KEY = "ui/resourceUri"
    # `_meta.ui.csp` members of a UI template (`McpUiResourceCsp`), keyed by their Ruby option name.
    CSP_KEYS = {
      connect_domains: :connectDomains,
      resource_domains: :resourceDomains,
      frame_domains: :frameDomains,
      base_uri_domains: :baseUriDomains,
    }.freeze
    # `_meta.ui.permissions` members of a UI template, keyed by their Ruby option name.
    PERMISSION_KEYS = {
      camera: :camera,
      microphone: :microphone,
      geolocation: :geolocation,
      clipboard_write: :clipboardWrite,
    }.freeze
    HOST_NAME = /[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*/i.freeze
    # A host builds its Content Security Policy by joining the declared origins with spaces, so a value holding
    # a space, a `;` or a quote would add directives of its own, and a bare `*` or scheme would allow every origin.
    # The patterns are applied to ASCII Strings only: under `i`, `[a-z]` also matches U+212A and U+017F.
    CSP_ORIGIN = %r{\A(?:https?|wss?)://(?:(?:\*\.)?#{HOST_NAME}|\[[0-9a-f:.]+\])(?::\d{1,5})?\z}i.freeze
    # Each host defines the format of a sandbox domain, so the check is kept small: a non-empty ASCII String without
    # spaces or control characters. ASCII is a rule of this helper, not of the specification.
    SANDBOX_DOMAIN = /\A[!-~]+\z/.freeze
    private_constant :CSP_KEYS, :PERMISSION_KEYS, :HOST_NAME, :CSP_ORIGIN, :SANDBOX_DOMAIN

    extend self

    # The `capabilities.extensions` fragment advertising Apps support. Pass to
    # `MCP::Server::Capabilities.new(extensions: ...)` or `support_extensions(...)`,
    # or merge into a client's `connect(capabilities: { extensions: ... })`.
    def capability(mime_types: [RESOURCE_MIME_TYPE])
      { EXTENSION_ID => { mimeTypes: mime_types } }
    end

    # Builds an `MCP::Resource` for a UI template, enforcing the spec's MUSTs:
    # a `ui://` URI and the `text/html;profile=mcp-app` MIME type by default.
    def ui_resource(uri:, name:, mime_type: RESOURCE_MIME_TYPE, **rest)
      validate_uri!(uri, "MCP Apps template URIs")

      Resource.new(uri: uri, name: name, mime_type: mime_type, **rest)
    end

    # Builds the `_meta` of a UI template (`UIResourceMeta` under `_meta.ui`), merged non-destructively into
    # caller-supplied `meta`. Hosts read it from the `resources/list` entry and from each `resources/read`
    # content item, so {Apps.html_resource} writes it to both. Which one wins when they differ is left open by
    # the 2026-01-26 specification; its draft gives the content item precedence.
    #
    # - `csp`: a Hash of origin lists the host turns into the Content Security Policy of the sandbox. Keys are
    #   `connect_domains`, `resource_domains`, `frame_domains`, and `base_uri_domains` (or the camelCase names
    #   of the specification). An omitted or empty list keeps the restrictive default. Each origin is a scheme
    #   (`http`, `https`, `ws` or `wss`), a host that may start with `*.`, and an optional port, with nothing after it.
    # - `permissions`: browser capabilities the UI requests, any of `:camera`, `:microphone`, `:geolocation`,
    #   and `:clipboard_write`, as an Array of names or as the Hash of the specification (`{ camera: {} }`).
    #   Hosts MAY honor them.
    # - `domain`: a dedicated sandbox origin. Its format is defined by each host.
    # - `prefers_border`: whether the host should draw a border and background around the UI.
    #
    # Without any of them a `ui` member of `meta` is kept as it is, and the result has none otherwise.
    # With one of them the `ui` member is built from these keywords alone.
    def resource_meta(csp: nil, permissions: nil, domain: nil, prefers_border: nil, meta: nil)
      raise ArgumentError, "meta must be a Hash (got #{meta.class})" unless meta.nil? || meta.is_a?(Hash)

      unless domain.nil?
        # The domain is the receiver of `match?` so that code scanning does not take it for the pattern.
        if !domain.is_a?(String) || !domain.ascii_only? || !domain.match?(SANDBOX_DOMAIN)
          raise ArgumentError, "domain must be a non-empty ASCII String without spaces or control characters (got #{domain.inspect})"
        end
      end

      unless prefers_border.nil? || prefers_border == true || prefers_border == false
        raise ArgumentError, "prefers_border must be true or false (got #{prefers_border.inspect})"
      end

      ui_entry = {
        csp: csp.nil? ? nil : csp_entry(csp),
        permissions: permissions.nil? ? nil : permissions_entry(permissions),
        domain: domain,
        prefersBorder: prefers_border,
      }.compact.freeze

      merged = (meta || {}).dup
      write_meta(merged, :ui, ui_entry) unless ui_entry.empty?
      merged
    end

    # Builds one `resources/read` content item for a UI template: the HTML document as `text`, with
    # the `text/html;profile=mcp-app` MIME type. Returns a Hash, usable both as the return value of
    # a `resources_read_handler` block and from the `contents` of a class-based resource. `meta` is
    # the content item's `_meta`, typically built with {Apps.resource_meta}.
    def html_contents(uri:, html:, meta: nil)
      validate_uri!(uri, "MCP Apps template URIs")
      validate_html!(html)
      raise ArgumentError, "meta must be a Hash (got #{meta.class})" unless meta.nil? || meta.is_a?(Hash)

      contents = { uri: uri, mimeType: RESOURCE_MIME_TYPE, text: html }
      contents[:_meta] = meta unless meta.nil? || meta.empty?
      contents
    end

    # Builds a UI template that the server both lists and serves: a class-based `MCP::Resource` whose
    # `contents` returns the HTML document, so no `resources_read_handler` is needed. The HTML is given as
    # `html:` or as a block evaluated on every `resources/read`; a block may declare `server_context:`.
    # `csp`, `permissions`, `domain`, and `prefers_border` are the options of {Apps.resource_meta} and
    # populate `_meta.ui` on the list entry and on the content item. Other keywords (`title:`, `description:`,
    # `icons:`, `annotations:`, `size:`) are those of `MCP::Resource.define`. The MIME type is always
    # `text/html;profile=mcp-app`, so `mime_type:` is refused.
    def html_resource(uri:, name:, html: nil, csp: nil, permissions: nil, domain: nil, prefers_border: nil, meta: nil, **rest, &block)
      validate_uri!(uri, "MCP Apps template URIs")
      raise ArgumentError, "html_resource always uses #{RESOURCE_MIME_TYPE}; mime_type: is not accepted" if rest.key?(:mime_type)
      raise ArgumentError, "pass either html: or a block, not both" if html && block
      raise ArgumentError, "html: or a block is required" unless html || block

      validate_html!(html) unless html.nil?

      template_meta = resource_meta(csp: csp, permissions: permissions, domain: domain, prefers_border: prefers_border, meta: meta)
      template_meta = template_meta.empty? ? nil : template_meta.freeze
      # The rule of `MCP::Server` for `contents`: a `server_context` keyword or a `**` parameter opts in.
      takes_context = block&.parameters&.any? do |type, key|
        type == :keyrest || (key == :server_context && [:key, :keyreq].include?(type))
      end

      # `contents` takes `server_context:` only when the block does. The server treats contents that take it as built
      # for the request and never marks them for shared caches on its own, which a template given as `html:`,
      # or by a block that does not take the context, has no reason to pay for. A block that depends on the caller
      # some other way has to take `server_context:` to keep its reads out of shared caches.
      contents = if takes_context
        ->(server_context: nil) { [Apps.html_contents(uri: uri, html: block.call(server_context: server_context), meta: template_meta)] }
      else
        -> { [Apps.html_contents(uri: uri, html: block ? block.call : html, meta: template_meta)] }
      end

      Resource.define(uri: uri, name: name, mime_type: RESOURCE_MIME_TYPE, meta: template_meta, **rest, &contents)
    end

    # Builds the tool `_meta` linking a tool to its UI template, merged non-destructively into
    # caller-supplied `meta`. `visibility` restricts who sees the tool (an array of `"model"` / `"app"`).
    # `legacy: true` also writes the flat `"ui/resourceUri"` alias, matching the reference server helper
    # that keeps both key shapes in sync for older hosts.
    def tool_meta(resource_uri:, visibility: nil, meta: nil, legacy: false)
      validate_uri!(resource_uri, "resource_uri")

      ui_entry = { resourceUri: resource_uri }
      ui_entry[:visibility] = visibility if visibility

      merged = (meta || {}).dup
      write_meta(merged, :ui, ui_entry)
      write_meta(merged, RESOURCE_URI_META_KEY.to_sym, resource_uri) if legacy
      merged
    end

    # Whether the client declared Apps support for `mime_type` in its `capabilities.extensions`
    # (symbol or string keys). UI-enabled tools use this to fall back to a text-only result for
    # clients without the extension.
    def client_supports?(client_capabilities, mime_type: RESOURCE_MIME_TYPE)
      extensions = read_key(client_capabilities, :extensions)
      declaration = read_key(extensions, EXTENSION_ID)
      return false unless declaration.is_a?(Hash)

      mime_types = read_key(declaration, :mimeTypes)

      # A declaration without mimeTypes advertises the extension without narrowing.
      return true if mime_types.nil?

      mime_types.is_a?(Array) && mime_types.include?(mime_type)
    end

    private

    # Caller meta may name the member with a String key. Left next to the Symbol key written here,
    # it would be a second member of the same name once serialized, which the json gem refuses from 3.0 on.
    def write_meta(meta, key, value)
      meta.delete(key.to_s)
      meta[key] = value
    end

    # The document is sent as the `text` of a JSON message, which is written as UTF-8.
    def validate_html!(html)
      raise ArgumentError, "html must be a String (got #{html.class})" unless html.is_a?(String)

      return if convertible_to_utf8?(html)

      raise ArgumentError, "html cannot be sent as UTF-8 text (got a String tagged #{html.encoding}); " \
        "read a file with `File.read(path, encoding: \"UTF-8\")`"
    end

    def convertible_to_utf8?(text)
      return false unless text.valid_encoding?
      return true if text.encoding == Encoding::UTF_8

      text.encode(Encoding::UTF_8)
      true
    rescue EncodingError
      false
    end

    def validate_uri!(uri, label)
      return if uri.is_a?(String) && uri.start_with?(URI_SCHEME)

      raise ArgumentError, "#{label} must start with #{URI_SCHEME.inspect} (got #{uri.inspect})"
    end

    def csp_entry(csp)
      raise ArgumentError, "csp must be a Hash (got #{csp.class})" unless csp.is_a?(Hash)

      csp.each_with_object({}) do |(key, origins), entry|
        member = wire_key(CSP_KEYS, key) || raise(ArgumentError, "unknown csp key #{key.inspect}; expected one of #{CSP_KEYS.keys.join(", ")}")
        unless origins.is_a?(Array) && origins.all? { |origin| origin.is_a?(String) && origin.ascii_only? && CSP_ORIGIN.match?(origin) }
          raise ArgumentError,
            "csp #{key} must be an Array of origins such as \"https://api.example.com\" or \"https://*.example.com\" (got #{origins.inspect})"
        end

        entry[member] = origins.map { |origin| origin.dup.freeze }.freeze
      end.freeze
    end

    def permissions_entry(permissions)
      unless permissions.is_a?(Array) || permissions.is_a?(Hash)
        raise ArgumentError, "permissions must be an Array or a Hash (got #{permissions.class})"
      end
      if permissions.is_a?(Hash) && !permissions.each_value.all? { |options| options.is_a?(Hash) && options.empty? }
        raise ArgumentError, "each permission of a permissions Hash must map to an empty Hash (got #{permissions.inspect})"
      end

      names = permissions.is_a?(Hash) ? permissions.keys : permissions
      names.each_with_object({}) do |permission, entry|
        member = wire_key(PERMISSION_KEYS, permission) ||
          raise(ArgumentError, "unknown permission #{permission.inspect}; expected one of #{PERMISSION_KEYS.keys.join(", ")}")

        entry[member] = {}.freeze
      end.freeze
    end

    # The specification's camelCase name for `key`, given as a Ruby option name or as that camelCase name.
    def wire_key(keys, key)
      return unless key.is_a?(Symbol) || key.is_a?(String)

      keys[key.to_sym] || keys.values.find { |member| member == key.to_sym }
    end

    def read_key(hash, key)
      return unless hash.is_a?(Hash)

      value = hash[key.to_sym]
      value.nil? ? hash[key.to_s] : value
    end
  end
end
