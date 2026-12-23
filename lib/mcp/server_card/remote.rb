# frozen_string_literal: true

require "uri"

module MCP
  class ServerCard
    # One HTTP endpoint of the server a card describes: its transport, its URL, and what a client has to supply
    # to connect (`headers` and the `variables` that the URL and the header values reference in `{curly_braces}`).
    #
    # A card is public, so nothing here may be a credential. Four mistakes that would publish one are refused:
    #
    # - a URL that spells out userinfo (`https://user:password@...`) is refused, while one that only references
    #   variables there (`https://{user}:{password}@...`) is not;
    # - an input marked `is_secret` describes a value the user supplies, so it may not carry a `default`
    #   or `choices`, and its `value` has to reference a variable (`"Bearer {token}"`);
    # - an `Authorization`, `Proxy-Authorization` or `Cookie` header is held to the same rules whether or not
    #   it is marked `is_secret`;
    # - a variable that fills a secret header, or the userinfo of the URL, may not carry a `default`, `choices`
    #   or a `value`.
    #
    # These catch slips, not intent: a credential in the path or the query of a URL, in a `description`
    # or a `placeholder`, or in a header or a variable that is not marked `is_secret` and fills none of the above,
    # cannot be told from public data.
    #
    # Inputs are Hashes, with the keys in snake_case or in the camelCase of the schema:
    # `description`, `is_required`, `is_secret`, `format` (`"string"`, `"number"`, `"boolean"` or `"filepath"`),
    # `default`, `placeholder`, `value`, `choices`; a header also has `name` and its own `variables`.
    class Remote
      STREAMABLE_HTTP = "streamable-http"
      SSE = "sse"
      TYPES = [STREAMABLE_HTTP, SSE].freeze

      # `\s` of the schema's pattern is that of ECMA-262, which covers the Unicode spaces and U+FEFF.
      NOT_SPACE = '[^\s\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]'
      URL_PATTERN = %r{\A(?:https?://#{NOT_SPACE}+|\{[a-zA-Z_][a-zA-Z0-9_]*\}#{NOT_SPACE}*)\z}.freeze
      MAX_DEPTH = 64
      # The two readings of where the authority starts. Whatever precedes a `//` counts as the scheme,
      # since variables may spell it in part or in whole; and a leading variable may stand for the `://` as well,
      # so that the authority starts right behind it. What either reading finds is treated as userinfo.
      # A variable that holds a `/` or an `@` anywhere else moves the authority beyond what a pattern can tell.
      USERINFO = [%r{\A[^/?#]*//([^/?#]*)@}, %r{\A([^/?#]*)@}].freeze
      CREDENTIAL_HEADERS = ["authorization", "proxy-authorization", "cookie"].freeze
      # A field name of RFC 9110: a token.
      HEADER_NAME = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/.freeze
      VARIABLE_NAME = /\A[a-zA-Z_][a-zA-Z0-9_]*\z/.freeze
      VARIABLE_REFERENCE = /\{[a-zA-Z_][a-zA-Z0-9_]*\}/.freeze
      INPUT_FORMATS = ["string", "number", "boolean", "filepath"].freeze
      INPUT_KEYS = {
        "description" => :description,
        "isRequired" => :isRequired,
        "is_required" => :isRequired,
        "isSecret" => :isSecret,
        "is_secret" => :isSecret,
        "format" => :format,
        "default" => :default,
        "placeholder" => :placeholder,
        "value" => :value,
        "choices" => :choices,
      }.freeze
      HEADER_KEYS = INPUT_KEYS.merge("name" => :name, "variables" => :variables).freeze
      REMOTE_KEYS = {
        "type" => :type,
        "url" => :url,
        "headers" => :headers,
        "variables" => :variables,
        "supportedProtocolVersions" => :supported_protocol_versions,
        "supported_protocol_versions" => :supported_protocol_versions,
        "extensionsInfo" => :extensions_info,
        "extensions_info" => :extensions_info,
      }.freeze
      # A `_meta` key with its prefix, which is mandatory for an extension identifier: dot-separated labels, a slash,
      # and a name.
      LABEL = /[a-zA-Z](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?/.freeze
      EXTENSION_IDENTIFIER = %r{\A#{LABEL}(?:\.#{LABEL})*/(?:[a-zA-Z0-9](?:[a-zA-Z0-9._-]*[a-zA-Z0-9])?)?\z}.freeze
      private_constant :NOT_SPACE,
        :MAX_DEPTH,
        :URL_PATTERN,
        :USERINFO,
        :CREDENTIAL_HEADERS,
        :HEADER_NAME,
        :VARIABLE_NAME,
        :VARIABLE_REFERENCE,
        :INPUT_FORMATS,
        :INPUT_KEYS,
        :HEADER_KEYS,
        :REMOTE_KEYS,
        :LABEL,
        :EXTENSION_IDENTIFIER

      attr_reader :type, :url, :headers, :variables, :supported_protocol_versions, :extensions_info

      class << self
        # Returns `value` when it is already a `Remote`, builds one from a Hash, and refuses anything else.
        def from(value)
          return value if value.is_a?(Remote)
          raise ArgumentError, "A remote must be an MCP::ServerCard::Remote or a Hash (got #{value.class})" unless value.is_a?(Hash)

          keywords = value.each_with_object({}) do |(key, member), result|
            keyword = REMOTE_KEYS[key.to_s] if key.is_a?(Symbol) || key.is_a?(String)
            raise ArgumentError, "unknown remote key #{key.inspect}; expected one of #{REMOTE_KEYS.values.uniq.join(", ")}" unless keyword
            raise ArgumentError, "a remote has #{keyword} more than once (#{key.inspect})" if result.key?(keyword)

            result[keyword] = member
          end
          raise ArgumentError, "A remote requires url" unless keywords.key?(:url)

          new(**keywords)
        end
      end

      # @param url [String] the URL of the endpoint, starting with `http://`, `https://` or a `{variable}`
      # @param type [String] `"streamable-http"` or `"sse"`
      # @param headers [Array<Hash>, nil] the headers a client sends, each an input with a `name`
      # @param variables [Hash{String, Symbol => Hash}, nil] the inputs the URL references
      # @param supported_protocol_versions [Array<String>, nil] the MCP protocol versions the endpoint serves
      # @param extensions_info [Hash{String => Hash}, nil] what an extension publishes ahead of a connection,
      #   keyed by its identifier; an entry does not say that the server supports the extension
      def initialize(url:, type: STREAMABLE_HTTP, headers: nil, variables: nil, supported_protocol_versions: nil, extensions_info: nil)
        raise ArgumentError, "type must be one of #{TYPES.join(", ")} (got #{type.inspect})" unless TYPES.include?(type)

        @type = type.dup.freeze
        @url = checked_url(url)
        @headers = headers.nil? ? nil : checked_headers(headers)
        @variables = variables.nil? ? nil : checked_variables(variables, "variables")
        refuse_filled_variables(@variables, referenced_variables(userinfo_readings(@url).join), "the userinfo of the url")
        @headers&.each do |header|
          next unless header[:isSecret] || CREDENTIAL_HEADERS.include?(header[:name].downcase)

          refuse_filled_variables(@variables, referenced_variables(header[:value]), "the #{header[:name]} header")
        end
        @supported_protocol_versions = supported_protocol_versions.nil? ? nil : checked_versions(supported_protocol_versions)
        @extensions_info = extensions_info.nil? ? nil : checked_extensions_info(extensions_info)
      end

      def to_h
        {
          type: type,
          url: url,
          headers: headers,
          variables: variables,
          supportedProtocolVersions: supported_protocol_versions,
          extensionsInfo: extensions_info,
        }.compact
      end

      private

      def checked_url(url)
        raise ArgumentError, "url must be a String of valid UTF-8 (got #{url.class})" unless ServerCard.text?(url)

        # Userinfo is looked for first, so that a URL refused for its form is not shown with a credential in it.
        if literal_userinfo?(url)
          raise ArgumentError, "url must not spell out userinfo, only reference a {variable} there: a Server Card is public"
        end

        # The URL is the receiver so that code scanning does not take it for the pattern.
        unless url.match?(URL_PATTERN)
          raise ArgumentError, "url must start with http://, https:// or a {variable} and hold no whitespace (got #{url.inspect})"
        end

        url.dup.freeze
      end

      def referenced_variables(text)
        text.to_s.scan(/\{([a-zA-Z_][a-zA-Z0-9_]*)\}/).flatten
      end

      # The authority ends at the first `/`, `?` or `#`, and what precedes its last `@` is userinfo.
      def userinfo_readings(url)
        USERINFO.map { |reading| url[reading, 1] }.compact
      end

      # Userinfo made of variables and the one `:` between user and password names no credential;
      # anything else in it is refused.
      def literal_userinfo?(url)
        userinfo_readings(url).any? { |userinfo| !userinfo.gsub(VARIABLE_REFERENCE, "").sub(":", "").empty? }
      end

      def checked_headers(headers)
        raise ArgumentError, "headers must be an Array (got #{headers.class})" unless headers.is_a?(Array)

        headers.map do |header|
          input = checked_input(header, "a header", HEADER_KEYS)
          unless input[:name].is_a?(String) && HEADER_NAME.match?(input[:name])
            raise ArgumentError, "a header requires a name that is an HTTP field name (got #{input[:name].inspect})"
          end
          if CREDENTIAL_HEADERS.include?(input[:name].downcase)
            refuse_secret_values(input, "the #{input[:name]} header", secret: true)
          end

          input
        end.freeze
      end

      def checked_variables(variables, label)
        raise ArgumentError, "#{label} must be a Hash (got #{variables.class})" unless variables.is_a?(Hash)

        variables.each_with_object({}) do |(name, input), result|
          unless (name.is_a?(Symbol) || name.is_a?(String)) && ServerCard.text?(name.to_s) && VARIABLE_NAME.match?(name.to_s)
            raise ArgumentError, "a variable name must be letters, digits and underscores, not starting with a digit (got #{name.inspect})"
          end

          result[name.to_s.freeze] = checked_input(input, "variable #{name}", INPUT_KEYS)
        end.freeze
      end

      def checked_input(input, label, keys)
        raise ArgumentError, "#{label} must be a Hash (got #{input.class})" unless input.is_a?(Hash)

        members = input.each_with_object({}) do |(key, value), result|
          member = keys[key.to_s] if key.is_a?(Symbol) || key.is_a?(String)
          raise ArgumentError, "unknown key #{key.inspect} in #{label}; expected one of #{keys.values.uniq.join(", ")}" unless member
          raise ArgumentError, "#{label} has #{member} more than once (#{key.inspect})" if result.key?(member)

          result[member] = checked_input_member(member, value, label)
        end
        refuse_secret_values(members, label)

        members.freeze
      end

      def checked_input_member(member, value, label)
        case member
        when :isRequired, :isSecret
          return value if value == true || value == false

          raise ArgumentError, "#{member} of #{label} must be true or false (got #{value.inspect})"
        when :format
          return value.dup.freeze if INPUT_FORMATS.include?(value)

          raise ArgumentError, "format of #{label} must be one of #{INPUT_FORMATS.join(", ")} (got #{value.inspect})"
        when :choices
          return value.map { |choice| choice.dup.freeze }.freeze if value.is_a?(Array) && value.all? { |choice| ServerCard.text?(choice) }

          raise ArgumentError, "choices of #{label} must be an Array of Strings (got #{value.class})"
        when :variables
          checked_variables(value, "variables of #{label}")
        else
          return value.dup.freeze if ServerCard.text?(value)

          raise ArgumentError, "#{member} of #{label} must be a String of valid UTF-8 (got #{value.class})"
        end
      end

      def refuse_secret_values(members, label, secret: members[:isSecret])
        return unless secret

        if members.key?(:default) || members.key?(:choices)
          raise ArgumentError, "#{label} is secret, so it must not carry a default or choices: a Server Card is public"
        end
        if members.key?(:value) && !VARIABLE_REFERENCE.match?(members[:value])
          raise ArgumentError, "#{label} is secret, so its value must reference a {variable}, not spell the secret out"
        end

        refuse_filled_variables(members[:variables], members[:variables]&.keys, label)
      end

      # A variable that fills a secret is supplied by the user, so the card may not say what it holds.
      def refuse_filled_variables(variables, names, label)
        names&.each do |name|
          variable = variables && variables[name]
          next unless variable && (variable.key?(:default) || variable.key?(:choices) || variable.key?(:value))

          raise ArgumentError,
            "variable #{name} fills #{label}, which is secret, so it must not carry a default, choices or a value: " \
              "a Server Card is public"
        end
      end

      def checked_versions(versions)
        unless versions.is_a?(Array) && versions.all? { |version| ServerCard.text?(version) && !version.empty? }
          raise ArgumentError, "supported_protocol_versions must be an Array of non-empty Strings (got #{versions.inspect})"
        end

        versions.map { |version| version.dup.freeze }.freeze
      end

      def checked_extensions_info(extensions_info)
        raise ArgumentError, "extensions_info must be a Hash (got #{extensions_info.class})" unless extensions_info.is_a?(Hash)

        extensions_info.each_with_object({}) do |(identifier, info), result|
          name = identifier.to_s if identifier.is_a?(Symbol) || identifier.is_a?(String)
          unless ServerCard.text?(name) && EXTENSION_IDENTIFIER.match?(name)
            raise ArgumentError, "an extensions_info key must be an extension identifier such as \"com.example/name\" (got #{identifier.inspect})"
          end
          raise ArgumentError, "extensions_info for #{identifier} must be a Hash (got #{info.class})" unless info.is_a?(Hash)

          result[identifier.to_s.freeze] = checked_json_value(info, "extensions_info for #{identifier}")
        end.freeze
      end

      # A frozen copy of `value`, which has to be what the `JSONValue` of the Server Card schema admits: a String,
      # an Integer, `true`, `false`, an Array, or a Hash keyed by Strings or Symbols. The schema admits no `null`
      # and no number with a fraction; a Float is refused whatever its value, so that what is written is an integer.
      # The depth limit turns a value that contains itself into an `ArgumentError`.
      def checked_json_value(value, label, depth = 0)
        raise ArgumentError, "#{label} is nested deeper than #{MAX_DEPTH} levels" if depth > MAX_DEPTH

        case value
        when String
          raise ArgumentError, "#{label} must hold Strings of valid UTF-8 (got #{value.inspect})" unless ServerCard.text?(value)

          value.dup.freeze
        when Integer, true, false
          value
        when Array
          value.map { |item| checked_json_value(item, label, depth + 1) }.freeze
        when Hash
          value.each_with_object({}) do |(key, member), result|
            unless key.is_a?(Symbol) || ServerCard.text?(key)
              raise ArgumentError, "#{label} must have Symbol or valid UTF-8 String keys (got #{key.inspect})"
            end

            result[key.is_a?(String) ? key.dup.freeze : key] = checked_json_value(member, label, depth + 1)
          end.freeze
        else
          raise ArgumentError,
            "#{label} must hold Strings, Integers, true, false, Arrays and Hashes only (got #{value.inspect})"
        end
      end
    end
  end
end
