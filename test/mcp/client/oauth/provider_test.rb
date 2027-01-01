# frozen_string_literal: true

require "test_helper"
require "mcp/client/oauth"

module MCP
  class Client
    module OAuth
      class ProviderTest < Minitest::Test
        # Builds a complete Provider argument hash whose `client_metadata`
        # registers the same `redirect_uri` that is being asserted on.
        # The registered-URI check in `Provider#initialize` requires the two to
        # match, so accept-path tests need them paired.
        def args_for(redirect_uri)
          {
            client_metadata: {
              redirect_uris: [redirect_uri],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: redirect_uri,
            redirect_handler: ->(_url) {},
            callback_handler: -> { ["code", "state"] },
          }
        end

        def test_initialize_accepts_https_redirect_uri
          provider = Provider.new(**args_for("https://app.example.com/callback"))

          assert_equal("https://app.example.com/callback", provider.redirect_uri)
        end

        def test_initialize_accepts_loopback_http_redirect_uri
          ["http://localhost/callback", "http://127.0.0.1:3000/cb", "http://[::1]/cb"].each do |uri|
            provider = Provider.new(**args_for(uri))
            assert_equal(uri, provider.redirect_uri)
          end
        end

        def test_inspect_prints_no_value_of_the_token_request_params_and_nothing_of_a_custom_storage
          storage = Struct.new(:tokens).new({ "access_token" => "the-secret" })
          provider = Provider.new(**args_for("https://app.example.com/callback"), storage: storage, token_request_params: { "api_key" => "the-secret" })

          assert_includes(provider.inspect, 'token_request_params=["api_key"]')
          refute_includes(provider.inspect, "the-secret")
          refute_includes(Flow.new(provider: provider).inspect, "the-secret")
        end

        def test_initialize_defaults_http_client_customizer_to_nil
          assert_nil(Provider.new(**args_for("https://app.example.com/callback")).http_client_customizer)
        end

        def test_initialize_keeps_the_http_client_customizer
          customizer = ->(_faraday) {}
          provider = Provider.new(**args_for("https://app.example.com/callback"), http_client_customizer: customizer)

          assert_same(customizer, provider.http_client_customizer)
        end

        def test_initialize_rejects_a_non_callable_http_client_customizer
          # A connection object in place of a callable is the likely mistake.
          error = assert_raises(ArgumentError) do
            Provider.new(**args_for("https://app.example.com/callback"), http_client_customizer: Object.new)
          end

          assert_equal("http_client_customizer must respond to call (got Object).", error.message)
        end

        def test_initialize_accepts_optional_scope_selector
          default_provider = Provider.new(**args_for("https://app.example.com/callback"))
          selector = ->(_candidates) { [] }
          provider = Provider.new(**args_for("https://app.example.com/callback"), scope_selector: selector)

          assert_nil(default_provider.scope_selector)
          assert_same(selector, provider.scope_selector)
        end

        def test_initialize_rejects_a_non_callable_scope_selector
          ["mcp:read", false].each do |selector|
            error = assert_raises(ArgumentError) do
              Provider.new(**args_for("https://app.example.com/callback"), scope_selector: selector)
            end

            assert_equal("scope_selector must respond to call (got #{selector.class}).", error.message)
          end
        end

        def test_initialize_rejects_non_loopback_http_redirect_uri
          # Communication Security: a non-loopback `http://` redirect URI would
          # let an attacker steal the authorization code from a network sniffer,
          # so the provider must refuse to construct.
          assert_raises(Provider::InsecureRedirectURIError) do
            Provider.new(**args_for("http://app.example.com/callback"))
          end
        end

        def test_initialize_rejects_non_http_scheme_redirect_uri
          assert_raises(Provider::InsecureRedirectURIError) do
            Provider.new(**args_for("ftp://app.example.com/callback"))
          end
        end

        def test_initialize_rejects_hostname_tricks_that_resemble_loopback
          ["http://127.attacker.com/cb", "http://127.0.0.1.evil.com/cb", "http://foo.localhost/cb"].each do |uri|
            assert_raises(Provider::InsecureRedirectURIError, "should reject #{uri}") do
              Provider.new(**args_for(uri))
            end
          end
        end

        def test_initialize_rejects_redirect_uri_not_listed_in_client_metadata
          # Per the OAuth Dynamic Client Registration response, the AS will
          # bind the client_id to a specific set of redirect_uris and reject any
          # authorization request that uses something else. Detect that mismatch
          # at Provider construction so the failure surfaces immediately.
          args = args_for("http://localhost:0/callback")
          args[:redirect_uri] = "http://localhost:0/different"

          assert_raises(Provider::UnregisteredRedirectURIError) do
            Provider.new(**args)
          end
        end

        def test_initialize_accepts_redirect_uri_with_string_keys_in_client_metadata
          # `client_metadata` is hand-built by callers, so accept either symbol
          # or string keys for `redirect_uris`.
          args = args_for("http://localhost:0/callback")
          args[:client_metadata] = { "redirect_uris" => ["http://localhost:0/callback"] }

          provider = Provider.new(**args)
          assert_equal("http://localhost:0/callback", provider.redirect_uri)
        end

        def test_initialize_defaults_client_id_metadata_document_url_to_nil
          provider = Provider.new(**args_for("http://localhost:0/callback"))

          assert_nil(provider.client_id_metadata_document_url)
        end

        def test_initialize_accepts_https_client_id_metadata_document_url
          args = args_for("http://localhost:0/callback").merge(
            client_id_metadata_document_url: "https://app.example.com/client-metadata.json",
          )

          provider = Provider.new(**args)
          assert_equal(
            "https://app.example.com/client-metadata.json",
            provider.client_id_metadata_document_url,
          )
        end

        def test_initialize_rejects_http_client_id_metadata_document_url
          # The loopback `http` carve-out used for discovery does not extend to the CIMD URL:
          # the URL is sent to the AS as the OAuth `client_id` and travels off-loopback,
          # so MCP requires `https`.
          ["http://localhost:8080/client-metadata.json", "http://app.example.com/cm"].each do |uri|
            args = args_for("http://localhost:0/callback").merge(client_id_metadata_document_url: uri)
            assert_raises(Provider::InvalidClientIDMetadataDocumentURLError, "should reject #{uri}") do
              Provider.new(**args)
            end
          end
        end

        def test_initialize_rejects_non_https_scheme_client_id_metadata_document_url
          ["ftp://app.example.com/cm", "file:///cm", "foo://bar/cm"].each do |uri|
            args = args_for("http://localhost:0/callback").merge(client_id_metadata_document_url: uri)
            assert_raises(Provider::InvalidClientIDMetadataDocumentURLError, "should reject #{uri}") do
              Provider.new(**args)
            end
          end
        end

        def test_initialize_rejects_client_id_metadata_document_url_without_path
          # The CIMD document is a discrete resource, not the origin.
          # A bare origin or root-path URL would let two different deployments at
          # the same origin shadow each other under one `client_id`.
          ["https://app.example.com", "https://app.example.com/"].each do |uri|
            args = args_for("http://localhost:0/callback").merge(client_id_metadata_document_url: uri)
            assert_raises(Provider::InvalidClientIDMetadataDocumentURLError, "should reject #{uri}") do
              Provider.new(**args)
            end
          end
        end

        def test_initialize_rejects_client_id_metadata_document_url_with_fragment
          # A fragment is never sent to the server; embedding one in the `client_id` value
          # would make the OAuth `client_id` and the URL the AS dereferences point at different artifacts.
          args = args_for("http://localhost:0/callback").merge(
            client_id_metadata_document_url: "https://app.example.com/cm#frag",
          )
          assert_raises(Provider::InvalidClientIDMetadataDocumentURLError) do
            Provider.new(**args)
          end
        end

        def test_initialize_rejects_client_id_metadata_document_url_with_query
          args = args_for("http://localhost:0/callback").merge(
            client_id_metadata_document_url: "https://app.example.com/cm?x=1",
          )
          assert_raises(Provider::InvalidClientIDMetadataDocumentURLError) do
            Provider.new(**args)
          end
        end

        def test_initialize_rejects_client_id_metadata_document_url_with_userinfo
          # Embedding credentials in the `client_id` leaks them to every AS
          # log line and to the conformance audit trail.
          args = args_for("http://localhost:0/callback").merge(
            client_id_metadata_document_url: "https://user:pass@app.example.com/cm",
          )
          assert_raises(Provider::InvalidClientIDMetadataDocumentURLError) do
            Provider.new(**args)
          end
        end

        def test_initialize_rejects_client_id_metadata_document_url_with_dot_segments
          # `https://x/a/./b` and `https://x/a/b` are RFC 3986 equivalent,
          # so accepting both would let one client publish under two `client_id` values.
          # Reject `.`/`..` (including percent-encoded `.`).
          [
            "https://app.example.com/./cm",
            "https://app.example.com/a/../cm",
            "https://app.example.com/%2E/cm",
          ].each do |uri|
            args = args_for("http://localhost:0/callback").merge(client_id_metadata_document_url: uri)
            assert_raises(Provider::InvalidClientIDMetadataDocumentURLError, "should reject #{uri}") do
              Provider.new(**args)
            end
          end
        end

        def test_authorization_flow_is_authorization_code
          provider = Provider.new(**args_for("https://app.example.com/callback"))

          assert_equal(:authorization_code, provider.authorization_flow)
        end

        def test_token_request_params_is_nil_by_default
          provider = Provider.new(**args_for("https://app.example.com/callback"))

          assert_nil(provider.token_request_params)
        end

        def test_initialize_keeps_a_frozen_copy_of_token_request_params
          params = { "audience" => +"https://api.example.com" }
          provider = Provider.new(**args_for("https://app.example.com/callback"), token_request_params: params)

          params["audience"] << "/changed"

          assert_equal({ "audience" => "https://api.example.com" }, provider.token_request_params)
          assert_predicate(provider.token_request_params, :frozen?)
        end

        def test_initialize_rejects_token_request_params_that_the_sdk_sets_itself
          error = assert_raises(Flow::InvalidTokenRequestParamsError) do
            Provider.new(**args_for("https://app.example.com/callback"), token_request_params: { "code" => "x" })
          end

          assert_includes(error.message, '"code"')
        end

        def test_initialize_defaults_issuer_to_nil_without_a_warning
          [{}, { issuer: nil }].each do |args|
            provider = nil

            assert_output("", "") { provider = Provider.new(**args_for("https://app.example.com/callback"), **args) }

            assert_nil(provider.issuer)
          end
        end

        def test_initialize_keeps_a_frozen_copy_of_the_issuer_and_stores_none_of_it
          issuer = +"https://auth.example.com"
          provider = Provider.new(**args_for("https://app.example.com/callback"), issuer: issuer)

          issuer << "/changed"

          assert_equal("https://auth.example.com", provider.issuer)
          assert_predicate(provider.issuer, :frozen?)
          assert_nil(provider.client_information)
          assert_nil(provider.tokens)
        end

        def test_initialize_accepts_an_https_issuer_and_a_loopback_http_issuer
          [
            "https://auth.example.com", "https://auth.example.com/", "https://auth.example.com/tenant", "HTTPS://auth.example.com",
            "http://127.0.0.1:9292", "http://localhost:8080/auth", "http://[::1]:9292"
          ].each do |issuer|
            provider = Provider.new(**args_for("https://app.example.com/callback"), issuer: issuer)

            assert_equal(issuer, provider.issuer)
          end
        end

        def test_initialize_rejects_an_issuer_that_is_not_an_issuer_url
          [
            "", " ", :issuer, false, 123, :"https://auth.example.com", URI("https://auth.example.com"),
            "auth.example.com", "ftp://auth.example.com", "https://", "https://auth.example.com/ metadata",
            "https://auth.example.com/?tenant=1", "https://auth.example.com/#section",
            "http://auth.example.com", "http://10.0.0.5", "http://localhost.example.com", "http://127.attacker.example"
          ].each do |issuer|
            error = assert_raises(ArgumentError, issuer.inspect) do
              Provider.new(**args_for("https://app.example.com/callback"), issuer: issuer)
            end

            assert_instance_of(ArgumentError, error)
            assert_equal(
              "issuer must be the authorization server's issuer URL as its metadata states it, over HTTPS " \
                "(HTTP only on a loopback address) and without query or fragment, got #{issuer.inspect}.",
              error.message,
            )
          end
        end

        def test_initialize_accepts_a_missing_callback_handler
          arguments = args_for("https://app.example.com/callback")
          arguments.delete(:callback_handler)
          provider = Provider.new(**arguments)

          assert_nil(provider.callback_handler)
          assert_equal(Provider::DEFAULT_PENDING_AUTHORIZATION_MAX_AGE, provider.pending_authorization_max_age)
        end

        def test_delete_pending_authorization_returns_the_removed_entry
          arguments = args_for("https://app.example.com/callback")
          arguments.delete(:callback_handler)
          provider = Provider.new(**arguments)
          provider.save_pending_authorization("state-1", { "code_verifier" => "v1" })

          assert_equal({ "code_verifier" => "v1" }, provider.delete_pending_authorization("state-1"))
          assert_nil(provider.delete_pending_authorization("state-1"))
        end

        def test_initialize_rejects_storage_that_cannot_hold_a_pending_authorization_without_a_callback_handler
          storage_class = Class.new do
            attr_accessor :tokens, :client_information

            def save_tokens(tokens)
              @tokens = tokens
            end

            def save_client_information(info)
              @client_information = info
            end
          end
          arguments = args_for("https://app.example.com/callback")
          arguments.delete(:callback_handler)

          error = assert_raises(Provider::PendingAuthorizationStorageError) do
            Provider.new(**arguments, storage: storage_class.new)
          end

          assert_includes(error.message, "save_pending_authorization, pending_authorization, delete_pending_authorization")
        end

        def test_initialize_accepts_storage_without_pending_authorization_methods_when_a_callback_handler_is_given
          storage = Object.new

          provider = Provider.new(**args_for("https://app.example.com/callback"), storage: storage)

          assert_same(storage, provider.storage)
        end

        def test_initialize_rejects_a_pending_authorization_max_age_that_is_not_a_positive_integer
          [0, -1, 1.5, "600", nil].each do |max_age|
            assert_raises(ArgumentError) do
              Provider.new(**args_for("https://app.example.com/callback"), pending_authorization_max_age: max_age)
            end
          end
        end

        def test_in_memory_storage_keeps_pending_authorizations_by_state
          storage = InMemoryStorage.new
          storage.save_pending_authorization("state-1", { "code_verifier" => "v1" })
          storage.save_pending_authorization("state-2", { "code_verifier" => "v2" })

          assert_equal({ "code_verifier" => "v1" }, storage.pending_authorization("state-1"))

          storage.delete_pending_authorization("state-1")

          assert_nil(storage.pending_authorization("state-1"))
          assert_equal({ "code_verifier" => "v2" }, storage.pending_authorization("state-2"))
        end

        def test_in_memory_storage_drops_pending_authorizations_older_than_the_max_age_when_one_is_saved
          storage = InMemoryStorage.new(pending_authorization_max_age: 60)
          now = Time.now.to_i
          storage.save_pending_authorization("stale", { "code_verifier" => "v1", "created_at" => now - 61 })
          storage.save_pending_authorization("fresh", { "code_verifier" => "v2", "created_at" => now - 30 })
          storage.save_pending_authorization("undated", { "code_verifier" => "v3" })

          assert_nil(storage.pending_authorization("stale"), "the stale entry is dropped by the save that follows it")

          storage.save_pending_authorization("new", { "code_verifier" => "v4", "created_at" => now })

          assert_equal("v2", storage.pending_authorization("fresh")["code_verifier"])
          assert_equal("v3", storage.pending_authorization("undated")["code_verifier"])
          assert_equal("v4", storage.pending_authorization("new")["code_verifier"])
          assert_equal("v4", storage.delete_pending_authorization("new")["code_verifier"])
          assert_nil(storage.delete_pending_authorization("new"))
        end

        def test_the_default_storage_drops_pending_authorizations_at_the_provider_max_age
          arguments = args_for("https://app.example.com/callback")
          arguments.delete(:callback_handler)
          provider = Provider.new(**arguments, pending_authorization_max_age: 30)
          now = Time.now.to_i
          provider.save_pending_authorization("stale", { "code_verifier" => "v1", "created_at" => now - 31 })

          provider.save_pending_authorization("fresh", { "code_verifier" => "v2", "created_at" => now })

          assert_nil(provider.pending_authorization("stale"))
          assert_equal("v2", provider.pending_authorization("fresh")["code_verifier"])
        end

        def test_in_memory_storage_rejects_a_pending_authorization_max_age_that_is_not_a_positive_integer
          [0, -1, 1.5, "600", nil].each do |max_age|
            error = assert_raises(ArgumentError) { InMemoryStorage.new(pending_authorization_max_age: max_age) }

            assert_equal("pending_authorization_max_age must be a positive Integer number of seconds (got #{max_age.inspect}).", error.message)
          end
        end

        def test_in_memory_storage_inspect_shows_no_secrets
          storage = InMemoryStorage.new
          storage.save_tokens("access_token" => "secret-token", "refresh_token" => "secret-refresh")
          storage.save_client_information("client_id" => "client-1", "client_secret" => "secret-client")
          storage.save_pending_authorization("state-1", { "code_verifier" => "secret-verifier", "created_at" => Time.now.to_i })

          refute_includes(storage.inspect, "secret")
          assert_includes(storage.inspect, "tokens=[present]")
          assert_includes(storage.inspect, "pending_authorizations=1")
          refute_includes(storage.inspect, "\n")
          assert_includes(InMemoryStorage.new.inspect, "tokens=nil")
        end
      end
    end
  end
end
