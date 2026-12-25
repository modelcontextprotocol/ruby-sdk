# frozen_string_literal: true

module MCP
  class Client
    module OAuth
      # Shared token/credential persistence for the OAuth provider classes
      # (`Provider` for the authorization-code flow, `ClientCredentialsProvider`
      # for the client_credentials flow, and `CrossAppAccessProvider` for the jwt-bearer flow).
      # The grants differ in how they authenticate, but all read and write the same two pieces of state
      # through a `storage` object: the token response and the client information. This module supplies
      # that delegation so the `Flow` orchestrator can treat any provider uniformly.
      #
      # Including classes must set `@storage` to an object responding to `tokens`,
      # `save_tokens(tokens)`, `client_information`, and `save_client_information(info)`
      # (see `InMemoryStorage`).
      module StorageBackedProvider
        # Optional `->(request) { true | false }` hook, called with an `AuthorizationRequest`.
        # An MCP server names its own authorization server and the scopes to ask for, so this is where
        # an embedding application sees both before the request is made and can decline to proceed.
        # `nil` (the default) authorizes whatever the server asked for, which is the behavior every
        # MCP SDK has today.
        attr_reader :authorization_request_validator

        # Optional Hash of String keys and values added to every token request the provider makes, for parameters
        # the authorization server requires beyond the grant itself (RFC 6749 Section 8.2 leaves room for them;
        # Auth0's `audience` is the usual one). `nil` (the default) adds nothing.
        # Set through `frozen_token_request_params`, which refuses a key `Flow` sets itself or a wrongly shaped value
        # with `Flow::InvalidTokenRequestParamsError`.
        attr_reader :token_request_params

        # Optional callable invoked with the `Faraday::Connection` the flow builds for its own requests,
        # after the SDK's defaults and before its origin guard (see `Flow.build_http_client`), so an application can
        # add middleware to discovery, registration, and token requests or swap their adapter. `nil` (the default)
        # keeps the default connection. The transport's own connection and customizer block never serve these requests:
        # they are bound to the MCP server URL and carry headers meant for that server.
        attr_reader :http_client_customizer

        def access_token
          tokens&.dig("access_token") || tokens&.dig(:access_token)
        end

        def tokens
          @storage.tokens
        end

        def save_tokens(tokens)
          @storage.save_tokens(tokens)
        end

        def client_information
          @storage.client_information
        end

        def save_client_information(info)
          @storage.save_client_information(info)
        end

        def clear_tokens!
          @storage.save_tokens(nil)
        end

        def inspect
          "#<#{self.class} token_request_params=#{(@token_request_params || {}).keys.inspect} storage=#{@storage.class}>"
        end

        private

        # Constructors call this before writing to `storage`, so a rejected provider leaves it untouched.
        # The copy has its own frozen keys and values, so a later change to the caller's Hash, to a key,
        # or to a value cannot alter what is sent to the token endpoint. Keys are copied explicitly
        # because `Hash` copies and freezes only keys whose class is exactly `String`.
        def frozen_token_request_params(params)
          return if params.nil?

          problem = Flow.token_request_params_problem(params)
          raise Flow::InvalidTokenRequestParamsError, "token_request_params #{problem}" if problem

          params.each_with_object({}) { |(key, value), copy| copy[key.dup.freeze] = value.dup.freeze }.freeze
        end

        # Returns `customizer` when it is `nil` or callable and raises otherwise, so a connection object passed
        # in place of a callable fails at construction rather than at the first `401`.
        def validated_http_client_customizer(customizer)
          return customizer if customizer.nil? || customizer.respond_to?(:call)

          raise ArgumentError, "http_client_customizer must respond to call (got #{customizer.class})."
        end
      end
    end
  end
end
