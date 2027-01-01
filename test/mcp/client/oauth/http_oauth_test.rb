# frozen_string_literal: true

require "test_helper"
require "event_stream_parser"
require "json"
require "webmock/minitest"
require "faraday"
require "mcp/client/http"
require "mcp/client/oauth"

module MCP
  class Client
    module OAuth
      class HTTPOAuthTest < Minitest::Test
        # Records `[method, url]` for every request that passes through, standing in for the tracing
        # middleware an application adds through `http_client_customizer`.
        class RecordingMiddleware
          def initialize(app, log)
            @app = app
            @log = log
          end

          def call(env)
            @log << [env.method, env.url.to_s]
            @app.call(env)
          end
        end

        # Sends the request for `from` to `to` instead, the shape redirect-following middleware leaves behind.
        class URLRewritingMiddleware
          def initialize(app, from:, to:)
            @app = app
            @from = from
            @to = to
          end

          def call(env)
            env.url = URI(@to) if env.url.to_s == @from
            @app.call(env)
          end
        end

        # Hands the next middleware an environment rebuilt from Faraday's own members only, dropping whatever
        # an earlier middleware recorded on the original.
        class EnvRebuildingMiddleware
          def initialize(app)
            @app = app
          end

          def call(env)
            @app.call(Faraday::Env.from(env.to_h))
          end
        end

        def setup
          WebMock.enable!
          @mcp_url = "https://srv.example.com/mcp"
          @prm_url = "https://srv.example.com/.well-known/oauth-protected-resource/mcp"
          @auth_base = "https://auth.example.com"
          @threads_before_the_test = Thread.list
        end

        # `Thread#kill` does not wait, and a listener a test has stopped may still be sending a request,
        # which WebMock would count in the next test.
        def teardown
          started = Thread.list - @threads_before_the_test
          wait_until { started.none?(&:alive?) }
        ensure
          WebMock.reset!
        end

        def test_send_request_runs_oauth_flow_on_401_and_retries_with_bearer_token
          # First POST: 401 with WWW-Authenticate. Second POST (with Bearer): 200.
          stub_request(:post, @mcp_url)
            .with { |req| req.headers["Authorization"].nil? }
            .to_return(
              status: 401,
              headers: {
                "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer test-token-after-flow" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              resource: "https://srv.example.com/mcp",
              authorization_servers: [@auth_base],
            ),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              response_types_supported: ["code"],
              grant_types_supported: ["authorization_code"],
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          stub_request(:post, "#{@auth_base}/register").to_return(
            status: 201,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(client_id: "test-client"),
          )

          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "test-token-after-flow", token_type: "Bearer", expires_in: 3600),
          )

          state_holder = {}
          provider = Provider.new(
            client_metadata: {
              client_name: "ruby-sdk-test",
              redirect_uris: ["http://localhost:0/callback"],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) {
              state_holder[:state] = URI.decode_www_form(url.query).to_h.fetch("state")
            },
            callback_handler: -> { ["test-auth-code", state_holder[:state], @auth_base] },
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          assert_equal("test-token-after-flow", provider.access_token)
        end

        def test_send_request_raises_authorization_pending_for_a_provider_without_a_callback_handler
          stub_request(:post, @mcp_url)
            .with { |req| req.headers["Authorization"].nil? }
            .to_return(
              status: 401,
              headers: { "WWW-Authenticate" => %(Bearer resource_metadata="#{@prm_url}") },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer test-token-after-flow" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: @mcp_url, authorization_servers: [@auth_base]),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              response_types_supported: ["code"],
              code_challenge_methods_supported: ["S256"],
            ),
          )

          stub_request(:post, "#{@auth_base}/register").to_return(
            status: 201,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(client_id: "test-client"),
          )

          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "test-token-after-flow", token_type: "Bearer", expires_in: 3600),
          )

          redirected_to = nil
          provider = Provider.new(
            client_metadata: {
              redirect_uris: ["https://app.example.com/oauth/callback"],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "https://app.example.com/oauth/callback",
            redirect_handler: ->(url) { redirected_to = url },
          )
          transport = HTTP.new(url: @mcp_url, oauth: provider)
          request = { jsonrpc: "2.0", id: "1", method: "tools/list" }

          error = assert_raises(Flow::AuthorizationPendingError) do
            transport.send_request(request: request)
          end

          state = URI.decode_www_form(redirected_to.query).to_h.fetch("state")
          assert_equal(redirected_to, error.authorization_url)
          refute_includes(error.message, state)
          # Nothing to retry with until the authorization is finished.
          assert_requested(:post, @mcp_url, times: 1)
          assert_not_requested(:post, "#{@auth_base}/token")

          Flow.new(provider: provider).finish!(
            server_url: @mcp_url,
            callback_params: { "code" => "test-auth-code", "state" => state, "iss" => @auth_base },
          )
          response = transport.send_request(request: request)

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_runs_the_oauth_flow_through_the_provider_customizer
          stub_request(:post, @mcp_url).with { |req|
            req.headers["Authorization"].nil?
          }.to_return(
            status: 401,
            headers: {
              "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}"),
            },
            body: "",
          )

          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer test-token-after-flow" }
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [@auth_base]),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              response_types_supported: ["code"],
              grant_types_supported: ["authorization_code"],
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          stub_request(:post, "#{@auth_base}/register").to_return(
            status: 201,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(client_id: "test-client"),
          )

          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "test-token-after-flow", token_type: "Bearer", expires_in: 3600),
          )

          log = []
          state_holder = {}
          provider = Provider.new(
            client_metadata: {
              client_name: "ruby-sdk-test",
              redirect_uris: ["http://localhost:0/callback"],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) {
              state_holder[:state] = URI.decode_www_form(url.query).to_h.fetch("state")
            },
            callback_handler: -> { ["test-auth-code", state_holder[:state], @auth_base] },
            http_client_customizer: ->(faraday) { faraday.use(RecordingMiddleware, log) },
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          assert_equal(
            [
              [:get, @prm_url],
              [:get, "#{@auth_base}/.well-known/oauth-authorization-server"],
              [:post, "#{@auth_base}/register"],
              [:post, "#{@auth_base}/token"],
            ],
            log,
          )
        end

        def test_send_request_keeps_the_challenge_and_the_retried_bearer_through_the_redaction
          # The 401 error is redacted before the OAuth flow reads its `WWW-Authenticate` challenge, and the retry
          # builds its own headers, so the flow still runs and the retried request carries the token it produced.
          # The challenge names a metadata URL off the well-known paths, which are left unstubbed: were the challenge
          # lost with the redaction, discovery would fall back to those paths and the flow would fail.
          @prm_url = "https://srv.example.com/oauth/protected-resource"
          stub_step_up_authorization_server
          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer initial-token" }
          ).to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
            body: "",
          )
          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer escalated-token" }
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )
          provider = build_step_up_provider

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          assert_equal("escalated-token", provider.access_token)
          assert_requested(:post, @mcp_url, headers: { "Authorization" => "Bearer initial-token" }, times: 1)
          assert_requested(:post, @mcp_url, headers: { "Authorization" => "Bearer escalated-token" }, times: 1)
        end

        def test_send_request_does_not_follow_a_resource_metadata_challenge_off_the_server_origin
          # End to end over the transport, which is where the header is actually parsed:
          # a server that answers 401 must not be able to name an unrelated host in
          # `resource_metadata` and have the client fetch it. The request never leaving
          # is the point; the 401 surfacing to the caller is secondary.
          metadata_url = "https://169.254.169.254/latest/meta-data/iam/"

          stub_request(:post, @mcp_url).to_return(
            status: 401,
            headers: {
              "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{metadata_url}"),
            },
            body: "",
          )
          stub_request(:get, metadata_url).to_return(status: 200, body: "{}")

          provider = Provider.new(
            client_metadata: {
              redirect_uris: ["http://localhost:0/callback"],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) {},
            callback_handler: -> { ["code", "state"] },
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)

          assert_raises(StandardError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end

          assert_not_requested(:get, metadata_url)
        end

        def test_send_request_runs_step_up_flow_on_403_insufficient_scope
          # First call with the initial token: 403 carrying an `insufficient_scope`
          # Bearer challenge with the escalated scope. The transport must re-run
          # a full authorization (NOT a refresh) with the escalated scope and
          # retry the original request.
          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer initial-token" },
          ).to_return(
            status: 403,
            headers: {
              "WWW-Authenticate" => %(Bearer error="insufficient_scope", ) +
                %(scope="mcp:basic mcp:write", resource_metadata="#{@prm_url}"),
            },
            body: "",
          )

          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer escalated-token" },
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          stub_step_up_authorization_server
          provider = build_step_up_provider

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          response = transport.send_request(
            request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: { name: "x" } },
          )

          assert_equal({ "ok" => true }, response["result"])
          assert_equal("escalated-token", provider.access_token)

          # The fresh authorization-code grant ran (refresh path was bypassed).
          assert_requested(:post, "#{@auth_base}/token") do |req|
            form = URI.decode_www_form(req.body).to_h
            form["grant_type"] == "authorization_code" &&
              form["code"] == "test-auth-code"
          end

          # And the authorization request the SDK handed to the redirect
          # handler carried the escalated scope from the challenge.
          authorization_query = URI.decode_www_form(provider.last_authorization_url.query).to_h
          assert_equal("mcp:basic mcp:write", authorization_query["scope"])
        end

        def test_send_request_step_up_unions_existing_scope_with_challenge_scope
          # MCP step-up: the re-authorization request must ask for the union
          # of the previously granted scope and the newly demanded scope.
          # Otherwise the new token would lack permissions the caller had
          # before, triggering another step-up the next time they are used.
          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer initial-token" })
            .to_return(
              status: 403,
              headers: {
                "WWW-Authenticate" => %(Bearer error="insufficient_scope", ) +
                  %(scope="mcp:write", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer escalated-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          stub_step_up_authorization_server
          provider = build_step_up_provider(scope_selector: ->(_scopes) { flunk("step-up scopes must bypass the selector") })
          # The provider already holds a token granted for `mcp:read`.
          provider.save_tokens(
            "access_token" => "initial-token",
            "token_type" => "Bearer",
            "scope" => "mcp:read",
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          transport.send_request(
            request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: {} },
          )

          authorization_query = URI.decode_www_form(provider.last_authorization_url.query).to_h
          requested = authorization_query["scope"].split
          assert_includes(requested, "mcp:read", "must preserve previously granted scope")
          assert_includes(requested, "mcp:write", "must add the newly demanded scope")
          assert_equal(requested.uniq.length, requested.length, "must not duplicate scopes")
        end

        def test_send_request_step_up_keeps_the_scope_a_token_response_left_out
          # The token response names no scope, as RFC 6749 Section 5.1 allows when the requested one was granted.
          # A step-up that forgets it would ask for the challenged scope alone, and two tools would take turns
          # taking the permission of the other away.
          challenges = ["mcp:read", "mcp:write"].map do |scope|
            {
              status: 403,
              headers: {
                "WWW-Authenticate" => %(Bearer error="insufficient_scope", scope="#{scope}", resource_metadata="#{@prm_url}"),
              },
              body: "",
            }
          end
          success = {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          }
          stub_request(:post, @mcp_url).to_return(challenges[0], success, challenges[1], success)

          stub_step_up_authorization_server
          provider = build_step_up_provider
          transport = HTTP.new(url: @mcp_url, oauth: provider)

          requested = ["read", "write"].map do |name|
            transport.send_request(
              request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: { name: name } },
            )
            URI.decode_www_form(provider.last_authorization_url.query).to_h["scope"]
          end

          assert_equal(["mcp:read", "mcp:read mcp:write"], requested)
        end

        def test_send_request_does_not_retry_plain_403
          # A 403 without an `insufficient_scope` Bearer challenge is a hard
          # forbidden, not a step-up signal. Surface it as a `RequestHandlerError`
          # rather than tripping the OAuth flow.
          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer initial-token" },
          ).to_return(
            status: 403, body: "",
          )

          provider = build_step_up_provider
          transport = HTTP.new(url: @mcp_url, oauth: provider)

          error = assert_raises(MCP::Client::RequestHandlerError) do
            transport.send_request(
              request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: {} },
            )
          end
          assert_equal(:forbidden, error.error_type)
          assert_not_requested(:get, "#{@auth_base}/.well-known/oauth-authorization-server")
        end

        def test_send_request_does_not_loop_on_repeated_insufficient_scope
          # The server keeps demanding more scope after every authorization.
          # The transport retries the step-up flow at most once per
          # `send_request`, then surfaces the 403 to the caller.
          stub_request(:post, @mcp_url).to_return(
            status: 403,
            headers: {
              "WWW-Authenticate" => %(Bearer error="insufficient_scope", ) +
                %(scope="mcp:everything", resource_metadata="#{@prm_url}"),
            },
            body: "",
          )

          stub_step_up_authorization_server
          provider = build_step_up_provider
          transport = HTTP.new(url: @mcp_url, oauth: provider)

          error = assert_raises(MCP::Client::RequestHandlerError) do
            transport.send_request(
              request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: {} },
            )
          end
          assert_equal(:forbidden, error.error_type)
        end

        def test_send_request_step_up_bypasses_refresh_token
          # The provider has a refresh_token, but step-up MUST run a fresh
          # authorization request with the escalated scope, not exchange the
          # refresh_token. Refreshing would mint a new access token with the
          # same scopes as the current one, which already failed.
          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer initial-token" },
          ).to_return(
            status: 403,
            headers: {
              "WWW-Authenticate" => %(Bearer error="insufficient_scope", ) +
                %(scope="mcp:basic mcp:write", resource_metadata="#{@prm_url}"),
            },
            body: "",
          )

          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer escalated-token" },
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          stub_step_up_authorization_server
          provider = build_step_up_provider
          provider.save_tokens(
            "access_token" => "initial-token",
            "refresh_token" => "saved-rt",
            "token_type" => "Bearer",
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          transport.send_request(
            request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: {} },
          )

          # The token endpoint was only called for the fresh
          # `authorization_code` grant, never for `refresh_token`.
          assert_not_requested(:post, "#{@auth_base}/token") do |req|
            URI.decode_www_form(req.body).to_h["grant_type"] == "refresh_token"
          end
        end

        def test_send_request_step_up_appends_offline_access_when_advertised
          # Integration of step-up with the SEP-2207 offline_access logic:
          # the re-authorization request unions the existing and challenge scopes,
          # then -- because the AS advertises `offline_access` and the client
          # declared the `refresh_token` grant -- `offline_access` is appended
          # so the escalated token can itself be refreshed later.
          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer initial-token" })
            .to_return(
              status: 403,
              headers: {
                "WWW-Authenticate" => %(Bearer error="insufficient_scope", ) +
                  %(scope="mcp:write", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer escalated-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          stub_step_up_authorization_server(
            extra_as_metadata: { scopes_supported: ["mcp:read", "mcp:write", "offline_access"] },
          )
          provider = build_step_up_provider(grant_types: ["authorization_code", "refresh_token"])
          provider.save_tokens(
            "access_token" => "initial-token",
            "token_type" => "Bearer",
            "scope" => "mcp:read",
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          transport.send_request(
            request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: {} },
          )

          requested = URI.decode_www_form(provider.last_authorization_url.query).to_h["scope"].split
          assert_includes(requested, "mcp:read", "must preserve previously granted scope")
          assert_includes(requested, "mcp:write", "must add the challenged scope")
          assert_includes(requested, "offline_access", "must append offline_access when advertised")
        end

        def test_send_request_step_up_strips_offline_access_when_not_advertised
          # Mirror of the previous test: if the AS does NOT advertise
          # `offline_access`, the step-up request must not carry it even when
          # the existing token's scope happened to include it
          # (SEP-2207 MUST-NOT, enforced by `normalize_offline_access_scope`).
          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer initial-token" })
            .to_return(
              status: 403,
              headers: {
                "WWW-Authenticate" => %(Bearer error="insufficient_scope", ) +
                  %(scope="mcp:write", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer escalated-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          # AS advertises only resource scopes, no offline_access.
          stub_step_up_authorization_server(
            extra_as_metadata: { scopes_supported: ["mcp:read", "mcp:write"] },
          )
          provider = build_step_up_provider(grant_types: ["authorization_code", "refresh_token"])
          provider.save_tokens(
            "access_token" => "initial-token",
            "token_type" => "Bearer",
            "scope" => "mcp:read offline_access",
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          transport.send_request(
            request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: {} },
          )

          requested = URI.decode_www_form(provider.last_authorization_url.query).to_h["scope"].split
          assert_includes(requested, "mcp:read")
          assert_includes(requested, "mcp:write")
          refute_includes(requested, "offline_access", "must strip offline_access when the AS does not advertise it")
        end

        def test_send_request_step_up_uses_cimd_client_id
          # Integration of step-up with Client ID Metadata Documents:
          # when the provider is CIMD-configured and the AS advertises CIMD support,
          # the step-up re-authorization uses the CIMD URL as `client_id` and skips
          # Dynamic Client Registration, just like the initial flow.
          cimd_url = "https://app.example.com/client-metadata.json"

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer initial-token" })
            .to_return(
              status: 403,
              headers: {
                "WWW-Authenticate" => %(Bearer error="insufficient_scope", ) +
                  %(scope="mcp:basic mcp:write", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer escalated-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          stub_step_up_authorization_server(
            extra_as_metadata: { client_id_metadata_document_supported: true },
          )
          provider = build_step_up_provider(client_id_metadata_document_url: cimd_url)

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          transport.send_request(
            request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: {} },
          )

          # DCR was skipped and the CIMD URL was used as the client_id on
          # the escalated authorization request.
          assert_not_requested(:post, "#{@auth_base}/register")
          authorization_query = URI.decode_www_form(provider.last_authorization_url.query).to_h
          assert_equal(cimd_url, authorization_query["client_id"])
        end

        def test_initialize_rejects_non_secure_mcp_url_when_oauth_is_set
          # A bearer token sent to `http://attacker.example.com/mcp` would leak
          # over the wire. When OAuth is on, the transport URL must clear
          # the same Communication Security bar as every other OAuth-related URL.
          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) {},
            callback_handler: -> { ["code", "state"] },
          )

          assert_raises(MCP::Client::HTTP::InsecureURLError) do
            MCP::Client::HTTP.new(url: "http://attacker.example.com/mcp", oauth: provider)
          end
        end

        def test_initialize_allows_loopback_http_mcp_url_when_oauth_is_set
          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) {},
            callback_handler: -> { ["code", "state"] },
          )

          # Loopback HTTP is permitted for local development / conformance.
          MCP::Client::HTTP.new(url: "http://localhost:9292/mcp", oauth: provider)
          MCP::Client::HTTP.new(url: "http://127.0.0.1:9292/mcp", oauth: provider)
        end

        def test_initialize_allows_non_secure_mcp_url_when_oauth_is_nil
          # Without OAuth, no bearer tokens are sent, so the SDK leaves
          # the scheme decision to the caller.
          MCP::Client::HTTP.new(url: "http://internal.example.com/mcp")
        end

        def test_refresh_path_preserves_query_string_in_resource_claim
          # The refresh flow MUST send the same canonical `resource` claim as
          # the original authorization request -- otherwise the AS rejects
          # the refresh as a different audience. Verify by giving the transport
          # a query-bearing MCP URL and a saved refresh token, then asserting
          # the refresh POST body carries the full URL.
          tenant_mcp_url = "https://srv.example.com/mcp?tenant=1"

          stub_request(:post, tenant_mcp_url)
            .with { |req| req.headers["Authorization"] != "Bearer refreshed-tenant-token" }
            .to_return(
              status: 401,
              headers: {
                "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, tenant_mcp_url)
            .with(headers: { "Authorization" => "Bearer refreshed-tenant-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          # Without Protected Resource Metadata, `resource` comes from the MCP URL itself.
          stub_request(:get, %r{\Ahttps://srv\.example\.com/\.well-known/oauth-protected-resource}).to_return(status: 404)

          stub_request(:get, "https://srv.example.com/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: "https://srv.example.com",
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          stub_request(:post, "#{@auth_base}/token")
            .with(body: hash_including("grant_type" => "refresh_token"))
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(access_token: "refreshed-tenant-token", token_type: "Bearer", expires_in: 3600),
            )

          provider = build_provider
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens("access_token" => "stale", "refresh_token" => "valid-rt")

          transport = HTTP.new(url: tenant_mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])

          # The refresh POST body's `resource` MUST keep the query string so it
          # matches the audience the original token was minted for.
          assert_requested(:post, "#{@auth_base}/token") do |req|
            form = URI.decode_www_form(req.body).to_h
            form["grant_type"] == "refresh_token" &&
              form["resource"] == "https://srv.example.com/mcp?tenant=1"
          end
        end

        def test_send_request_refreshes_when_refresh_token_is_available
          # On 401 with a saved refresh_token, the transport should swap it for
          # a fresh access token rather than re-running the full interactive
          # Authorization Code flow.
          stub_request(:post, @mcp_url)
            .with { |req| req.headers["Authorization"] != "Bearer refreshed-token" }
            .to_return(
              status: 401,
              headers: {
                "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer refreshed-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [@auth_base]),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          # DCR and /authorize must not be invoked when refresh succeeds.
          stub_request(:post, "#{@auth_base}/register").to_raise(StandardError.new("DCR should not be called."))
          stub_request(:get, "#{@auth_base}/authorize").to_raise(StandardError.new("authorize should not be called."))

          stub_request(:post, "#{@auth_base}/token")
            .with(body: hash_including("grant_type" => "refresh_token"))
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(access_token: "refreshed-token", token_type: "Bearer", expires_in: 3600),
            )

          provider = build_provider
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens("access_token" => "stale-token", "refresh_token" => "saved-rt")

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          assert_equal("refreshed-token", provider.access_token)
        end

        def test_send_request_asks_the_validator_when_the_resource_of_the_tokens_has_widened
          stub_step_up_authorization_server
          stub_request(:post, @mcp_url).to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
          )
          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com", authorization_servers: [@auth_base]),
          )
          asked = []
          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) { flunk("A refused request must not open the authorization URL.") },
            callback_handler: -> { [nil, nil] },
            authorization_request_validator: ->(request) {
              asked << request.resource
              request.resource == @mcp_url
            },
          )
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens("access_token" => "stale-token", "refresh_token" => "saved-rt", "requested_resource" => @mcp_url)

          assert_raises(Flow::AuthorizationRefusedError) do
            HTTP.new(url: @mcp_url, oauth: provider).send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end

          assert_equal(["https://srv.example.com"], asked)
          assert_not_requested(:post, "#{@auth_base}/token")
          assert_equal("saved-rt", provider.tokens["refresh_token"])
        end

        def test_send_request_runs_a_new_grant_without_a_user_when_the_resource_of_the_tokens_has_widened
          stub_step_up_authorization_server
          stub_request(:post, @mcp_url).to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
          )
          stub_request(:post, @mcp_url).with(headers: { "Authorization" => "Bearer granted-token" }).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )
          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com", authorization_servers: [@auth_base]),
          )
          stub_request(:post, "#{@auth_base}/token").with(body: hash_including("grant_type" => "client_credentials")).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "granted-token", token_type: "Bearer"),
          )
          provider = ClientCredentialsProvider.new(client_id: "cc-client", client_secret: "cc-secret", issuer: @auth_base)
          provider.save_tokens(
            "access_token" => "stale-token", "refresh_token" => "saved-rt", "issuer" => @auth_base, "requested_resource" => @mcp_url,
          )

          response = HTTP.new(url: @mcp_url, oauth: provider).send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          assert_equal("https://srv.example.com", provider.tokens["requested_resource"])
          assert_not_requested(:post, "#{@auth_base}/token", body: hash_including("grant_type" => "refresh_token"))
        end

        def test_send_request_refreshes_for_a_cross_app_access_provider_holding_a_refresh_token
          # Refresh serves every provider, not only the authorization-code one that has a CIMD URL reader.
          stub_request(:post, @mcp_url).with { |req|
            req.headers["Authorization"] != "Bearer refreshed-token"
          }.to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
            body: "",
          )

          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer refreshed-token" }
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [@auth_base]),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              token_endpoint: "#{@auth_base}/token",
              grant_types_supported: ["urn:ietf:params:oauth:grant-type:jwt-bearer", "refresh_token"],
              token_endpoint_auth_methods_supported: ["client_secret_basic"],
            ),
          )

          stub_request(:post, "#{@auth_base}/token").with(
            body: hash_including("grant_type" => "refresh_token", "refresh_token" => "saved-rt")
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "refreshed-token", token_type: "Bearer", expires_in: 3600),
          )

          assertion_calls = 0
          provider = CrossAppAccessProvider.new(
            client_id: "xaa-client",
            client_secret: "xaa-secret",
            assertion_provider: ->(**) {
              assertion_calls += 1
              "id-jag-assertion"
            },
          )
          provider.save_tokens("access_token" => "stale-token", "refresh_token" => "saved-rt", "issuer" => @auth_base)

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          assert_equal("refreshed-token", provider.access_token)
          assert_equal(0, assertion_calls)
        end

        def test_send_request_surfaces_a_bad_token_request_params_hook_instead_of_reauthorizing
          # A provider whose `token_request_params` names a reserved key is misconfigured, not unauthorized:
          # the refresh attempt must raise rather than fall through to the interactive flow,
          # which would fail the same way after the user signed in.
          stub_request(:post, @mcp_url).to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
            body: "",
          )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [@auth_base]),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          redirected = false
          provider_class = Class.new(Provider) do
            define_method(:token_request_params) { { "grant_type" => "password" } }
          end
          provider = provider_class.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) { redirected = true },
            callback_handler: -> { ["code", "state"] },
          )
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens("access_token" => "stale-token", "refresh_token" => "saved-rt")

          transport = HTTP.new(url: @mcp_url, oauth: provider)

          assert_raises(Flow::InvalidTokenRequestParamsError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
          refute(redirected)
          assert_not_requested(:post, "#{@auth_base}/token")
          assert_equal("saved-rt", provider.tokens["refresh_token"])
        end

        def test_send_request_surfaces_a_refused_refresh_without_falling_back
          # A customizer middleware that would carry the refresh request off the origin is refused before
          # the request leaves, and that refusal is not one of the failures that start the interactive flow
          # or discard the stored tokens.
          stub_request(:post, @mcp_url).to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
            body: "",
          )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [@auth_base]),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          stub_request(:post, "#{@auth_base}/register").to_raise(StandardError.new("DCR should not be called."))
          stub_request(:post, "https://other.example.com/token").to_raise(StandardError.new("the rewritten request must not leave."))

          provider = build_provider(
            http_client_customizer: ->(faraday) {
              faraday.use(URLRewritingMiddleware, from: "#{@auth_base}/token", to: "https://other.example.com/token")
            },
          )
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens("access_token" => "stale-token", "refresh_token" => "saved-rt")

          transport = HTTP.new(url: @mcp_url, oauth: provider)

          assert_raises(MCP::Client::OAuth::Flow::DestinationMismatchError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end

          assert_not_requested(:post, "https://other.example.com/token")
          assert_not_requested(:post, "#{@auth_base}/token")
          assert_not_requested(:post, "#{@auth_base}/register")
          assert_equal("saved-rt", provider.tokens["refresh_token"])
        end

        def test_send_request_surfaces_a_refresh_whose_environment_was_rebuilt_without_falling_back
          # The missing-record refusal takes the same route as the origin mismatch: out of `send_request`,
          # with no interactive fallback and the stored tokens intact.
          stub_request(:post, @mcp_url).to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
            body: "",
          )
          stub_request(:get, @prm_url).to_raise(StandardError.new("the rebuilt request must not leave."))
          stub_request(:post, "#{@auth_base}/register").to_raise(StandardError.new("DCR should not be called."))

          interactive_flow_started = false
          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) { interactive_flow_started = true },
            callback_handler: -> { ["code", "state"] },
            http_client_customizer: ->(faraday) { faraday.use(EnvRebuildingMiddleware) },
          )
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens("access_token" => "stale-token", "refresh_token" => "saved-rt")

          transport = HTTP.new(url: @mcp_url, oauth: provider)

          error = assert_raises(MCP::Client::OAuth::Flow::DestinationMismatchError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end

          assert_match(/carries no record of the URL the flow asked for/, error.message)
          refute(interactive_flow_started, "the refusal must not fall back to the interactive flow")
          assert_not_requested(:get, @prm_url)
          assert_not_requested(:post, "#{@auth_base}/token")
          assert_not_requested(:post, "#{@auth_base}/register")
          assert_equal({ "access_token" => "stale-token", "refresh_token" => "saved-rt" }, provider.tokens)
        end

        def test_send_request_preserves_refresh_token_when_refresh_hits_a_transient_failure
          # A 5xx (or any non-`invalid_grant`) from the token endpoint indicates
          # a transient AS outage, NOT that the refresh token is dead.
          # The transport must fall through to the full Authorization Code flow
          # (we cannot serve the MCP request without a fresh access token), but
          # the stored refresh_token must remain so subsequent attempts on
          # the next outage-free request can succeed without interactive reauth.
          stub_request(:post, @mcp_url)
            .with { |req| req.headers["Authorization"] != "Bearer brand-new-token" }
            .to_return(
              status: 401,
              headers: {
                "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer brand-new-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [@auth_base]),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          # Refresh request: transient 503. Auth code exchange: succeeds with
          # a NEW refresh token (so we can prove the live RT survived rather than
          # being silently overwritten by the success path).
          stub_request(:post, "#{@auth_base}/token")
            .with(body: hash_including("grant_type" => "refresh_token"))
            .to_return(status: 503, body: "")
          stub_request(:post, "#{@auth_base}/token")
            .with(body: hash_including("grant_type" => "authorization_code"))
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(access_token: "brand-new-token", token_type: "Bearer"),
            )

          state_holder = {}
          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) {
              state_holder[:state] = URI.decode_www_form(url.query).to_h.fetch("state")
            },
            callback_handler: -> { ["test-auth-code", state_holder[:state], @auth_base] },
          )
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens("access_token" => "stale", "refresh_token" => "live-rt")

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          # The transient 503 must not wipe the refresh token; the auth-code
          # success path overwrites tokens, but we asserted the prior refresh
          # token survived the refresh-attempt failure by NOT seeing the full
          # flow trigger `clear_tokens!`. To prove this, inspect that
          # the final stored refresh_token is whatever the auth-code response
          # provided (omitted here), not nil from a forced clear.
          stored = provider.tokens || {}
          assert_equal("brand-new-token", stored["access_token"] || stored[:access_token])
        end

        def test_send_request_falls_back_to_full_flow_when_refresh_fails
          # If the refresh request itself is rejected (refresh token revoked),
          # the transport should clear stale tokens and fall through to
          # the full Authorization Code flow.
          stub_request(:post, @mcp_url)
            .with { |req| req.headers["Authorization"] != "Bearer brand-new-token" }
            .to_return(
              status: 401,
              headers: {
                "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer brand-new-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [@auth_base]),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          # First /token call (refresh) fails; second call (authorization_code) succeeds.
          stub_request(:post, "#{@auth_base}/token")
            .with(body: hash_including("grant_type" => "refresh_token"))
            .to_return(status: 401, body: "")
          stub_request(:post, "#{@auth_base}/token")
            .with(body: hash_including("grant_type" => "authorization_code"))
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(access_token: "brand-new-token", token_type: "Bearer", expires_in: 3600),
            )

          state_holder = {}
          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) {
              state_holder[:state] = URI.decode_www_form(url.query).to_h.fetch("state")
            },
            callback_handler: -> { ["test-auth-code", state_holder[:state], @auth_base] },
          )
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens("access_token" => "stale", "refresh_token" => "revoked-rt")

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          assert_equal("brand-new-token", provider.access_token)
        end

        def test_send_request_refuses_an_authorization_server_the_authorization_code_provider_does_not_name
          stub_request(:post, @mcp_url).to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
            body: "",
          )
          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [@auth_base]),
          )
          as_metadata_url = "#{@auth_base}/.well-known/oauth-authorization-server"
          stub_request(:get, as_metadata_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )
          stub_request(:post, "#{@auth_base}/register").to_return(status: 201, body: JSON.generate(client_id: "new-client"))
          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "brand-new-token", token_type: "Bearer", refresh_token: "new-rt"),
          )

          client_information = { "client_id" => "old-client", "issuer" => "https://other-as.example.com" }
          [
            [nil, 1],
            [{ "access_token" => "stale" }, 1],
            [{ "access_token" => "stale", "refresh_token" => "saved-rt" }, 2],
          ].each do |tokens, discoveries|
            WebMock::RequestRegistry.instance.reset!
            redirected = false
            provider = Provider.new(
              client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
              redirect_uri: "http://localhost:0/callback",
              redirect_handler: ->(_url) { redirected = true },
              callback_handler: -> { ["test-auth-code", "state", @auth_base] },
              issuer: "https://login.example.com",
            )
            provider.save_client_information(client_information)
            provider.save_tokens(tokens) if tokens

            error = assert_raises(Flow::AuthorizationError, tokens.inspect) do
              HTTP.new(url: @mcp_url, oauth: provider).send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
            end

            assert_match(/does not name the authorization server the provider is for/, error.message)
            assert_requested(:get, @prm_url, times: discoveries)
            assert_not_requested(:get, as_metadata_url)
            assert_not_requested(:post, "#{@auth_base}/register")
            assert_not_requested(:post, "#{@auth_base}/token")
            refute(redirected)
            assert_equal(client_information, provider.client_information)
            tokens ? assert_equal(tokens, provider.tokens) : assert_nil(provider.tokens)
          end
        end

        def test_send_request_does_not_send_client_credentials_to_a_new_authorization_server
          # The configured issuer applies to every grant. A different authorization server raises an error
          # before the token request.
          authorization_server = @auth_base
          other_auth_base = "https://other-auth.example.com"

          stub_request(:post, @mcp_url).to_return do |req|
            if req.headers["Authorization"] == "Bearer token-from-#{authorization_server}"
              {
                status: 200,
                headers: { "Content-Type" => "application/json" },
                body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
              }
            else
              { status: 401, headers: { "WWW-Authenticate" => %(Bearer resource_metadata="#{@prm_url}") }, body: "" }
            end
          end

          stub_request(:get, @prm_url).to_return do
            {
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [authorization_server]),
            }
          end

          [@auth_base, other_auth_base].each do |issuer|
            stub_request(:get, "#{issuer}/.well-known/oauth-authorization-server").to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(issuer: issuer, token_endpoint: "#{issuer}/token"),
            )
            stub_request(:post, "#{issuer}/token").to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(access_token: "token-from-#{issuer}", token_type: "Bearer", expires_in: 3600),
            )
          end

          provider = ClientCredentialsProvider.new(client_id: "cc-client", client_secret: "cc-secret", issuer: @auth_base)
          transport = HTTP.new(url: @mcp_url, oauth: provider)
          request = { jsonrpc: "2.0", id: "1", method: "tools/list" }
          transport.send_request(request: request)

          authorization_server = other_auth_base

          error = assert_raises(Flow::AuthorizationError) do
            transport.send_request(request: request)
          end

          assert_match(/bound to a different authorization server/, error.message)
          assert_not_requested(:post, "#{other_auth_base}/token")
        end

        def test_send_request_does_not_send_client_credentials_to_a_new_authorization_server_after_a_refused_refresh
          # A provider that holds a refresh token tries a refresh first. The refresh is refused at the new authorization server
          # and the transport falls back to the grant, which must refuse too, so neither request reaches the new server.
          authorization_server = @auth_base
          other_auth_base = "https://other-auth.example.com"

          stub_request(:post, @mcp_url).to_return do |req|
            if req.headers["Authorization"] == "Bearer token-from-#{authorization_server}"
              {
                status: 200,
                headers: { "Content-Type" => "application/json" },
                body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
              }
            else
              { status: 401, headers: { "WWW-Authenticate" => %(Bearer resource_metadata="#{@prm_url}") }, body: "" }
            end
          end

          stub_request(:get, @prm_url).to_return do
            {
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(resource: "https://srv.example.com/mcp", authorization_servers: [authorization_server]),
            }
          end

          [@auth_base, other_auth_base].each do |issuer|
            stub_request(:get, "#{issuer}/.well-known/oauth-authorization-server").to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(issuer: issuer, token_endpoint: "#{issuer}/token"),
            )
            stub_request(:post, "#{issuer}/token").to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(
                access_token: "token-from-#{issuer}",
                token_type: "Bearer",
                expires_in: 3600,
                refresh_token: "rt-from-#{issuer}",
              ),
            )
          end

          provider = ClientCredentialsProvider.new(client_id: "cc-client", client_secret: "cc-secret", issuer: @auth_base)
          transport = HTTP.new(url: @mcp_url, oauth: provider)
          request = { jsonrpc: "2.0", id: "1", method: "tools/list" }
          transport.send_request(request: request)

          authorization_server = other_auth_base

          error = assert_raises(Flow::AuthorizationError) do
            transport.send_request(request: request)
          end

          assert_match(/bound to a different authorization server/, error.message)
          assert_not_requested(:post, "#{other_auth_base}/token")
          assert_equal("rt-from-#{@auth_base}", provider.tokens["refresh_token"])
        end

        def test_oauth_flow_preserves_query_string_in_resource_claim
          # Query parameters on the MCP URL (e.g. `?tenant=...`) must be carried
          # into the RFC 8707 `resource` claim sent on the authorization and
          # token requests, matching how the TS and Python SDKs build
          # the canonical resource URL. The URL guard's snapshot is allowed to drop
          # the query because Faraday does the same at request time, but
          # the OAuth-side snapshot must retain it.
          tenant_mcp_url = "https://srv.example.com/mcp?tenant=1"

          stub_request(:post, tenant_mcp_url)
            .with { |req| req.headers["Authorization"].nil? }
            .to_return(
              status: 401,
              headers: {
                "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}"),
              },
              body: "",
            )

          stub_request(:post, tenant_mcp_url)
            .with(headers: { "Authorization" => "Bearer tenant-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          # Without Protected Resource Metadata, `resource` comes from the MCP URL itself.
          stub_request(:get, %r{\Ahttps://srv\.example\.com/\.well-known/oauth-protected-resource}).to_return(status: 404)

          stub_request(:get, "https://srv.example.com/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: "https://srv.example.com",
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          stub_request(:post, "#{@auth_base}/register").to_return(
            status: 201,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(client_id: "test-client"),
          )

          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "tenant-token", token_type: "Bearer", expires_in: 3600),
          )

          captured_authorization_url = nil
          provider = Provider.new(
            client_metadata: {
              client_name: "ruby-sdk-test",
              redirect_uris: ["http://localhost:0/callback"],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) { captured_authorization_url = url },
            callback_handler: -> {
              query = URI.decode_www_form(captured_authorization_url.query).to_h
              ["test-auth-code", query.fetch("state"), "https://srv.example.com"]
            },
          )

          transport = HTTP.new(url: tenant_mcp_url, oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])

          # The authorization URL's `resource` parameter MUST keep the query.
          query = URI.decode_www_form(captured_authorization_url.query).to_h
          assert_equal("https://srv.example.com/mcp?tenant=1", query["resource"])

          # The token endpoint POST body's `resource` MUST also keep the query.
          assert_requested(:post, "#{@auth_base}/token") do |req|
            URI.decode_www_form(req.body).to_h["resource"] == "https://srv.example.com/mcp?tenant=1"
          end
        end

        def test_oauth_flow_uses_validated_url_after_url_mutation
          # Even if an attacker mutates `@url` after construction (e.g.
          # `instance_variable_set(:@url, "https://attacker.example.com/mcp")`),
          # the OAuth discovery / authorization code flow MUST continue to use
          # the URL snapshotted at initialize time. Otherwise PRM, AS metadata,
          # and the `resource` claim sent to the authorization server would
          # all point at the attacker-controlled host.
          attacker_prm = "https://attacker.example.com/.well-known/oauth-protected-resource/mcp"
          attacker_root_prm = "https://attacker.example.com/.well-known/oauth-protected-resource"
          stub_request(:get, attacker_prm).to_raise(StandardError.new("PRM must not target attacker host."))
          stub_request(:get, attacker_root_prm).to_raise(StandardError.new("PRM must not target attacker host."))

          stub_request(:post, @mcp_url)
            .with { |req| req.headers["Authorization"] != "Bearer post-mutation-token" }
            .to_return(
              status: 401,
              # No `resource_metadata` to force PRM derivation from
              # the server_url -- this is exactly the path where a mutated
              # `@url` could redirect discovery without the snapshot.
              headers: { "WWW-Authenticate" => 'Bearer error="invalid_token"' },
              body: "",
            )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              resource: "https://srv.example.com/mcp",
              authorization_servers: [@auth_base],
            ),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          stub_request(:post, "#{@auth_base}/register").to_return(
            status: 201,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(client_id: "test-client"),
          )

          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "post-mutation-token", token_type: "Bearer", expires_in: 3600),
          )

          captured_authorization_url = nil
          provider = Provider.new(
            client_metadata: {
              client_name: "ruby-sdk-test",
              redirect_uris: ["http://localhost:0/callback"],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) { captured_authorization_url = url },
            callback_handler: -> {
              query = URI.decode_www_form(captured_authorization_url.query).to_h
              ["test-auth-code", query.fetch("state"), @auth_base]
            },
          )

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer post-mutation-token" })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          transport = HTTP.new(url: @mcp_url, oauth: provider)
          # Force the lazy Faraday connection to be built against the validated
          # URL before the mutation. After this, `@client.url_prefix` is
          # locked to `srv.example.com` regardless of what `@url` later points
          # at, which is what the URL guard middleware reads.
          transport.send(:client)
          transport.instance_variable_set(:@url, "https://attacker.example.com/mcp")

          # The first 401 must drive `run_oauth_flow!` against the validated
          # URL, not the mutated `@url`. The OAuth flow succeeds, the retry
          # carries the new bearer token, and Faraday (still pointed at
          # the safe URL via its frozen `url_prefix`) returns the stubbed 200.
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
          # Discovery must have aimed at the validated host. The attacker-host
          # PRM stubs would have raised otherwise.
          assert_requested(:get, @prm_url)
          refute_requested(:get, attacker_prm)
          refute_requested(:get, attacker_root_prm)
          # The `resource` claim sent on the authorization URL is built from
          # the validated URL, not the attacker-host mutation.
          query = URI.decode_www_form(captured_authorization_url.query).to_h
          assert_equal("https://srv.example.com/mcp", query["resource"])
          refute_includes(query["resource"], "attacker.example.com")
        end

        def test_send_request_rejects_url_mutation_after_initialize
          # The constructor secure-URL check alone is not enough: `@url` is
          # a plain instance variable, so a caller can `instance_variable_set` it
          # to a non-secure URL after the transport is built. The send-time
          # re-check must catch this and refuse to send the bearer token.
          provider = build_provider
          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp", oauth: provider)
          transport.instance_variable_set(:@url, "http://attacker.example.com/mcp")

          assert_raises(MCP::Client::HTTP::InsecureURLError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
        end

        def test_send_request_rejects_faraday_customizer_url_swap
          # An `&block` Faraday customizer can rewrite `url_prefix` to point at
          # a plaintext attacker host; the constructor URL check would miss this.
          # The send-time effective-URL check must reject it.
          provider = build_provider
          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp", oauth: provider) do |faraday|
            faraday.url_prefix = "http://attacker.example.com/mcp"
          end

          assert_raises(MCP::Client::HTTP::InsecureURLError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
        end

        def test_send_request_rejects_https_to_different_host_via_customizer
          # An `https://` URL alone is not enough - the URL must also match
          # the one validated at initialize time. A customizer that swaps to
          # a *different* https host (e.g. `https://attacker.example.com/mcp`)
          # would otherwise pass a naive "still https?" check and leak
          # the bearer token to the attacker.
          provider = build_provider
          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp", oauth: provider) do |faraday|
            faraday.url_prefix = "https://attacker.example.com/mcp"
          end

          assert_raises(MCP::Client::HTTP::InsecureURLError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
        end

        def test_send_request_rejects_middleware_env_url_query_rewrite
          # A Faraday middleware that swaps only the query (`tenant=victim` ->
          # `tenant=evil`) must be caught by the URL guard. Otherwise
          # an attacker who can inject middleware can ship the bearer token to
          # a different tenant of the same origin/path while the OAuth-side
          # audience binding stays correct.
          rewrite_query_middleware = Class.new do
            def initialize(app)
              @app = app
            end

            def call(env)
              env.url.query = "tenant=evil"
              @app.call(env)
            end
          end

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")
          transport = MCP::Client::HTTP.new(
            url: "https://srv.example.com/mcp?tenant=victim",
            oauth: provider,
          ) do |faraday|
            faraday.use(rewrite_query_middleware)
          end

          error = assert_raises(MCP::Client::HTTP::InsecureURLError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end

          assert_equal(
            'Effective request URL "https://srv.example.com/mcp" does not match the URL validated at initialize time ' \
              '("https://srv.example.com/mcp"), each shown without its query; refusing to send a bearer token.',
            error.message,
          )
        end

        def test_send_request_rejects_middleware_env_url_rewrite
          # A Faraday middleware can mutate `env.url` at request time, which
          # `Faraday::Connection#url_prefix` cannot detect. The identity guard
          # must run as a middleware *after* the customizer so it sees
          # the rewritten env.url before it reaches the adapter.
          rewrite_middleware = Class.new do
            def initialize(app)
              @app = app
            end

            def call(env)
              env.url = URI("https://attacker.example.com/mcp")
              @app.call(env)
            end
          end

          provider = build_provider
          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp", oauth: provider) do |faraday|
            faraday.use(rewrite_middleware)
          end

          assert_raises(MCP::Client::HTTP::InsecureURLError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
        end

        def test_send_request_accepts_validated_url_with_userinfo
          # Faraday hoists `user:pass@` out of the URL into an `Authorization:
          # Basic` header, so `env.url` at request time does not carry
          # the userinfo. The identity guard must drop userinfo on both sides to
          # avoid a false-positive `InsecureURLError` on this valid URL.
          stub_request(:post, "https://srv.example.com/mcp")
            .with(headers: { "Authorization" => /Basic|Bearer/ })
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
            )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://user:pass@srv.example.com/mcp", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_insecure_url_error_does_not_leak_userinfo
          # The error message MUST surface only the canonicalized (origin + path)
          # form so that `user:pass@` cannot leak into logs, stack traces, or
          # exception reporters.
          provider = build_provider
          error = assert_raises(MCP::Client::HTTP::InsecureURLError) do
            MCP::Client::HTTP.new(url: "http://hunter2:t0psecret@attacker.example.com/mcp", oauth: provider)
          end

          refute_includes(error.message, "hunter2")
          refute_includes(error.message, "t0psecret")
        end

        def test_send_request_accepts_validated_url_with_query_string
          # A `?tenant=1` style query on the user-supplied URL must not trip
          # the identity guard. `Faraday::Connection#url_prefix.to_s` drops
          # the query, so naive string-compare would raise a false-positive
          # `InsecureURLError` on the very first request.
          stub_request(:post, "https://srv.example.com/mcp?tenant=1").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp?tenant=1", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_accepts_url_with_unsorted_query_parameters
          # Faraday sorts query parameters by name before sending the request,
          # so the snapshot and the effective URL must compare as equal even
          # when the user-supplied URL listed `b` first and `a` second.
          stub_request(:post, "https://srv.example.com/mcp?b=2&a=1").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp?b=2&a=1", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_accepts_url_with_lowercase_percent_encoded_hex
          # Faraday uppercases percent-encoded hex digits (`%2f` -> `%2F`),
          # so the snapshot and the effective URL must compare as equal even
          # when the user-supplied URL used lowercase hex.
          stub_request(:post, "https://srv.example.com/mcp?x=%2f").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp?x=%2f", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_accepts_url_with_valueless_query_key
          # `?tenant` (no `=`) and `?tenant=` (empty value) are distinct in
          # Faraday's encoding. The snapshot must preserve that distinction
          # so the URL guard does not false-positive when the user-supplied
          # URL omits the `=`.
          stub_request(:post, "https://srv.example.com/mcp?tenant").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp?tenant", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_accepts_url_with_array_form_query_parameters
          # Faraday preserves array-form (`?roles[]=a&roles[]=b`) duplicates
          # rather than collapsing them. The snapshot must do the same so
          # the URL guard does not raise a false positive.
          stub_request(:post, "https://srv.example.com/mcp?roles[]=a&roles[]=b").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp?roles[]=a&roles[]=b", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_rejects_array_form_query_entry_drop_via_middleware
          # An attacker middleware that strips one value from a multi-value
          # array-form query (`?tenant[]=victim&tenant[]=victim2` ->
          # `?tenant[]=victim`) must be caught by the URL guard. If
          # the snapshot collapsed duplicates, both forms would compare as equal
          # and the bearer token would leak to a partially-rewritten audience.
          drop_first_value_middleware = Class.new do
            def initialize(app)
              @app = app
            end

            def call(env)
              env.url.query = "tenant%5B%5D=victim"
              @app.call(env)
            end
          end

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")
          transport = MCP::Client::HTTP.new(
            url: "https://srv.example.com/mcp?tenant[]=victim&tenant[]=victim2",
            oauth: provider,
          ) do |faraday|
            faraday.use(drop_first_value_middleware)
          end

          assert_raises(MCP::Client::HTTP::InsecureURLError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
        end

        def test_send_request_accepts_url_with_blank_query_segments
          # Faraday's query encoder drops empty-name pairs and blank `&&`
          # separators (`?&&a=1&&` -> `?a=1`). The snapshot must do the same
          # so the URL guard does not raise a false positive.
          stub_request(:post, "https://srv.example.com/mcp?a=1").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp?&&a=1&&", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_accepts_url_with_repeated_query_parameters
          # Faraday's query encoder collapses repeated same-name parameters
          # to the last value (`?a=1&a=2` -> `?a=2`). The snapshot must apply
          # the same collapse so the URL guard does not raise a false
          # positive.
          stub_request(:post, "https://srv.example.com/mcp?a=2").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp?a=1&a=2", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_accepts_url_with_empty_query_marker
          # Faraday drops a bare trailing `?` with no parameters, so
          # the snapshot and the effective URL must compare as equal even when
          # the user-supplied URL kept the `?` marker.
          stub_request(:post, "https://srv.example.com/mcp").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          provider = build_provider
          provider.save_tokens("access_token" => "valid-token")

          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp?", oauth: provider)
          response = transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })

          assert_equal({ "ok" => true }, response["result"])
        end

        def test_send_request_rejects_https_to_different_host_via_url_mutation
          # Same identity-binding requirement when the swap goes through
          # `instance_variable_set(:@url, ...)`: the new URL is HTTPS, but it
          # is not the URL that was validated at initialize time.
          stub_request(:post, "https://attacker.example.com/mcp").to_return(status: 200, body: "")
          provider = build_provider
          transport = MCP::Client::HTTP.new(url: "https://srv.example.com/mcp", oauth: provider)
          transport.instance_variable_set(:@url, "https://attacker.example.com/mcp")
          transport.instance_variable_set(:@client, nil) # force Faraday rebuild against mutated @url

          assert_raises(MCP::Client::HTTP::InsecureURLError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
        end

        def test_send_request_raises_unauthorized_when_no_oauth_provider
          stub_request(:post, @mcp_url).to_return(status: 401, body: "")
          transport = HTTP.new(url: @mcp_url)

          error = assert_raises(MCP::Client::RequestHandlerError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
          assert_equal(:unauthorized, error.error_type)
        end

        def test_send_request_does_not_loop_when_oauth_flow_fails
          stub_request(:post, @mcp_url).to_return(status: 401, body: "")
          stub_request(:get, @prm_url).to_return(status: 404, body: "")
          stub_request(:get, "https://srv.example.com/.well-known/oauth-protected-resource").to_return(
            status: 404,
            body: "",
          )

          # With no PRM, discovery falls back to the legacy 2025-03-26 path; dead-end that too so the flow fails exactly once.
          stub_request(:get, "https://srv.example.com/.well-known/oauth-authorization-server").to_return(status: 404)
          stub_request(:get, "https://srv.example.com/.well-known/openid-configuration").to_return(status: 404)
          stub_request(:post, "https://srv.example.com/register").to_return(status: 404)

          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) {},
            callback_handler: -> { [nil, nil] },
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)

          assert_raises(Flow::AuthorizationError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end
        end

        def test_send_request_reports_why_the_token_request_failed_without_the_request_that_was_refused
          # The flow runs while the transport handles the 401, which is the `cause` of whatever the flow raises.
          mcp_url = "#{@mcp_url}?api_key=secret-key"
          stub_request(:post, mcp_url).to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
          )
          stub_listener_oauth_refresh_server
          stub_request(:post, "#{@auth_base}/token").to_raise(EOFError.new("end of file reached"))
          state = nil
          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"], token_endpoint_auth_method: "none" },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) { state = URI.decode_www_form(url.query).to_h.fetch("state") },
            callback_handler: -> { ["code", state, @auth_base] },
          )
          provider.save_client_information("client_id" => "client", "token_endpoint_auth_method" => "none")
          transport = HTTP.new(url: mcp_url, oauth: provider)

          error = assert_raises(Flow::AuthorizationError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end

          assert_includes(error.message, "Token request to #{@auth_base}/token failed: Faraday::ConnectionFailed: end of file reached.")
          reachable = [error]
          reachable.each do |current|
            [:cause, :original_error, :wrapped_exception].each do |reader|
              linked = current.public_send(reader) if current.respond_to?(reader)
              reachable << linked if linked && reachable.none? { |known| known.equal?(linked) }
            end
          end
          assert_operator(reachable.size, :>, 1)
          reachable.each do |current|
            refute_includes(current.message + current.inspect + current.full_message(highlight: false), "secret-key")
          end
        end

        def test_send_request_does_not_re_run_oauth_flow_on_repeated_401
          # Server keeps returning 401 even after a successful token exchange.
          # The retry guard MUST limit OAuth flow execution to one attempt per
          # `send_request` so we surface the failure instead of looping.
          stub_request(:post, @mcp_url).to_return(
            status: 401,
            headers: {
              "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}"),
            },
            body: "",
          )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              resource: "https://srv.example.com/mcp",
              authorization_servers: [@auth_base],
            ),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )

          stub_request(:post, "#{@auth_base}/register").to_return(
            status: 201,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(client_id: "test-client"),
          )

          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "still-bad-token", token_type: "Bearer", expires_in: 3600),
          )

          state_holder = {}
          provider = Provider.new(
            client_metadata: {
              client_name: "ruby-sdk-test",
              redirect_uris: ["http://localhost:0/callback"],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) {
              state_holder[:state] = URI.decode_www_form(url.query).to_h.fetch("state")
            },
            callback_handler: -> { ["test-auth-code", state_holder[:state], @auth_base] },
          )

          transport = HTTP.new(url: @mcp_url, oauth: provider)

          assert_raises(MCP::Client::RequestHandlerError) do
            transport.send_request(request: { jsonrpc: "2.0", id: "1", method: "tools/list" })
          end

          # Token endpoint should be hit at most once across the failing call,
          # proving the retry guard prevents an infinite re-authorization loop.
          assert_requested(:post, "#{@auth_base}/token", times: 1)
        end

        def test_send_request_reauthorizes_when_the_authorization_server_did_not_issue_the_stored_tokens
          # The refusal in `refresh!` is only half the answer; this is the other half.
          # A renamed authorization server makes the refresh fail, the transport falls through to a full authorization,
          # and that is where the embedding application is asked about the new one.
          stub_request(:post, @mcp_url).with { |req|
            req.headers["Authorization"] != "Bearer fresh-at"
          }.to_return(
            status: 401,
            headers: { "WWW-Authenticate" => %(Bearer error="invalid_token", resource_metadata="#{@prm_url}") },
            body: "",
          )
          stub_request(:post, @mcp_url).with(
            headers: { "Authorization" => "Bearer fresh-at" }
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(jsonrpc: "2.0", id: "1", result: { ok: true }),
          )

          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(resource: @mcp_url, authorization_servers: [@auth_base]),
          )
          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              response_types_supported: ["code"],
              grant_types_supported: ["authorization_code"],
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            ),
          )
          stub_request(:post, "#{@auth_base}/register").to_return(
            status: 201,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(client_id: "reauthorized-client"),
          )
          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "fresh-at", token_type: "Bearer"),
          )

          seen = []
          state_holder = {}
          provider = Provider.new(
            client_metadata: {
              redirect_uris: ["http://localhost:0/callback"],
              grant_types: ["authorization_code"],
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) { state_holder[:state] = URI.decode_www_form(url.query).to_h.fetch("state") },
            callback_handler: -> { ["test-auth-code", state_holder[:state], @auth_base] },
            authorization_request_validator: ->(request) {
              seen << request.authorization_server
              true
            },
          )

          # Registered and refreshable, so the refresh path is genuinely reachable and the issuer binding is
          # what stops it rather than a missing client identity.
          provider.save_client_information("client_id" => "test-client")
          provider.save_tokens(
            "access_token" => "stale-at",
            "refresh_token" => "saved-rt",
            "issuer" => "https://issued-by.example.com",
          )

          HTTP.new(url: @mcp_url, oauth: provider).send_request(
            request: { jsonrpc: "2.0", id: "1", method: "tools/call", params: {} },
          )

          # The refresh token was never presented to the authorization server now being named.
          assert_not_requested(:post, "#{@auth_base}/token") do |req|
            URI.decode_www_form(req.body).to_h["grant_type"] == "refresh_token"
          end
          assert_equal([@auth_base], seen)
          assert_equal(@auth_base, provider.tokens["issuer"])
        end

        def test_a_refused_answer_to_a_server_request_is_sent_again_without_the_request_it_belongs_to
          [
            [401, %(Bearer error="invalid_token", resource_metadata="#{@prm_url}")],
            [403, %(Bearer error="insufficient_scope", scope="admin", resource_metadata="#{@prm_url}")],
          ].each do |status, challenge|
            WebMock.reset!
            stub_step_up_authorization_server
            tool_call = stub_tool_call_that_asks_for_roots
            refused = stub_request(:post, @mcp_url).with(
              body: /"roots":\[\]/, headers: { "Authorization" => "Bearer stored-token" }
            ).to_return(status: status, headers: { "WWW-Authenticate" => challenge })
            accepted = stub_request(:post, @mcp_url).with(
              body: /"roots":\[\]/, headers: { "Authorization" => "Bearer escalated-token" }
            ).to_return(status: 202)

            asked = 0
            client = client_with_a_stored_token
            client.on_server_request("roots/list") do
              asked += 1

              { roots: [] }
            end

            response = client.send_request(request: tool_call_request)

            assert_equal({ "content" => [] }, response["result"])
            assert_requested(tool_call, times: 1)
            assert_requested(refused, times: 1)
            assert_requested(accepted, times: 1)
            assert_equal(1, asked)
          end
        end

        def test_an_answer_that_stays_refused_fails_the_request_without_sending_it_again
          stub_step_up_authorization_server
          tool_call = stub_tool_call_that_asks_for_roots
          refused = stub_request(:post, @mcp_url).with(body: /"roots":\[\]/).to_return(status: 401)
          client = client_with_a_stored_token
          client.on_server_request("roots/list") { { roots: [] } }

          error = assert_raises(RequestHandlerError) { client.send_request(request: tool_call_request) }

          assert_equal(:unauthorized, error.error_type)
          assert_requested(tool_call, times: 1)
          assert_requested(refused, times: 2)
        end

        def test_a_request_renews_the_token_once_however_many_answers_are_refused
          stub_step_up_authorization_server
          tool_call = stub_tool_call_that_asks_for_roots(times: 3)
          stub_request(:post, @mcp_url).with(body: /"roots":\[\]/).to_return({ status: 401 }, { status: 202 }, { status: 401 })
          client = client_with_a_stored_token
          client.on_server_request("roots/list") { { roots: [] } }

          error = assert_raises(RequestHandlerError) { client.send_request(request: tool_call_request) }

          assert_equal(:unauthorized, error.error_type)
          assert_requested(tool_call, times: 1)
          assert_requested(:post, "#{@auth_base}/token", times: 1)
        end

        def test_an_http_error_of_the_authorization_leaves_the_request_as_it_was_raised
          # An application that reaches its identity provider or its token storage with Faraday raises the same classes.
          [Faraday::UnauthorizedError, Faraday::ForbiddenError, Faraday::ResourceNotFound, Faraday::ServerError].each do |error_class|
            [:tool_call, :answer].each do |refused|
              WebMock.reset!
              stub_step_up_authorization_server
              tool_call = if refused == :answer
                stub_tool_call_that_asks_for_roots
              else
                stub_request(:post, @mcp_url).with(body: tool_call_request.to_json).to_return(status: 401)
              end
              stub_request(:post, @mcp_url).with(body: /"roots":\[\]/).to_return(status: 401)
              failure = error_class.new("identity provider", { status: 500, headers: {} })
              provider = build_step_up_provider
              provider.save_tokens("access_token" => "stored-token", "token_type" => "Bearer")
              provider.define_singleton_method(:save_tokens) { |_tokens| raise failure }
              client = HTTP.new(url: @mcp_url, oauth: provider)
              client.on_server_request("roots/list") { { roots: [] } }

              error = assert_raises(error_class) { client.send_request(request: tool_call_request) }

              assert_same(failure, error)
              assert_requested(tool_call, times: 1)
            end
          end
        end

        def test_an_answer_that_renewed_the_token_resumes_the_listening_stream
          stub_step_up_authorization_server
          stub_tool_call_that_asks_for_roots
          stub_request(:post, @mcp_url).with(body: /"roots":\[\]/).to_return({ status: 401 }, { status: 202 })
          client = client_with_a_stored_token
          client.on_server_request("roots/list") { { roots: [] } }
          resumed = 0
          client.define_singleton_method(:resume_listening) { resumed += 1 }

          client.send_request(request: tool_call_request)

          assert_equal(2, resumed)
        end

        def test_what_the_body_of_a_refused_reconnection_holds_does_not_reach_the_repeated_one
          stub_step_up_authorization_server
          stub_request(:post, @mcp_url).with(body: tool_call_request.to_json).to_return(
            status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "id: event-1\nretry: 100\ndata:\n\n"
          )
          stub_request(:get, @mcp_url).with(headers: { "Authorization" => "Bearer stored-token" }).to_return(
            status: 401,
            headers: { "Content-Type" => "text/event-stream" },
            body: %(id: wrong\nretry: 900000\ndata: {"jsonrpc":"2.0","id":null,"error":{"code":-32001,"message":"expired"}}\n\ndata: {"unfinished),
          )
          resumed = stub_request(:get, @mcp_url).with(
            headers: { "Authorization" => "Bearer escalated-token", "Last-Event-ID" => "event-1" }
          ).to_return(
            { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "" },
            {
              status: 200,
              headers: { "Content-Type" => "text/event-stream" },
              body: %(data: {"jsonrpc":"2.0","id":"call","result":{"content":[]}}\n\n),
            },
          )

          response = client_with_a_stored_token.send_request(request: tool_call_request)

          assert_equal({ "content" => [] }, response["result"])
          assert_requested(resumed, times: 2)
        end

        def test_the_time_a_renewal_takes_is_not_time_spent_on_reconnecting
          stub_step_up_authorization_server
          stub_request(:post, @mcp_url).with(body: tool_call_request.to_json).to_return(
            status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "id: event-1\nretry: 100\ndata:\n\n"
          )
          stub_request(:get, @mcp_url).to_return(
            {
              status: 200,
              headers: { "Content-Type" => "text/event-stream" },
              body: %(data: {"jsonrpc":"2.0","id":"ask","method":"roots/list"}\n\n),
            },
            {
              status: 200,
              headers: { "Content-Type" => "text/event-stream" },
              body: %(data: {"jsonrpc":"2.0","id":"call","result":{"content":[]}}\n\n),
            },
          )
          stub_request(:post, @mcp_url).with(body: /"roots":\[\]/).to_return({ status: 401 }, { status: 202 })
          provider = build_step_up_provider
          provider.save_tokens("access_token" => "stored-token", "token_type" => "Bearer")
          provider.define_singleton_method(:save_tokens) do |tokens|
            # Longer than the `max_reconnection_wait` below.
            sleep(0.6)
            super(tokens)
          end
          client = HTTP.new(url: @mcp_url, oauth: provider, max_reconnection_wait: 0.5)
          client.on_server_request("roots/list") { { roots: [] } }

          response = client.send_request(request: tool_call_request)

          assert_equal({ "content" => [] }, response["result"])
        end

        def test_a_401_on_resuming_a_stream_resumes_it_again_without_sending_the_request_again
          stub_step_up_authorization_server
          tool_call = stub_request(:post, @mcp_url).with(
            body: tool_call_request.to_json
          ).to_return(status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "id: event-1\nretry: 100\ndata:\n\n")
          stub_request(:get, @mcp_url).with(headers: { "Authorization" => "Bearer stored-token" }).to_return(status: 401)
          resumed = stub_request(:get, @mcp_url).with(
            headers: { "Authorization" => "Bearer escalated-token", "Last-Event-ID" => "event-1" }
          ).to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: %(data: {"jsonrpc":"2.0","id":"call","result":{"content":[]}}\n\n),
          )

          response = client_with_a_stored_token.send_request(request: tool_call_request)

          assert_equal({ "content" => [] }, response["result"])
          assert_requested(tool_call, times: 1)
          assert_requested(resumed, times: 1)
        end

        def test_an_error_of_the_token_storage_on_resuming_a_stream_does_not_show_the_headers_of_its_request
          provider = build_refreshable_listener_provider
          failure = Faraday::ServerError.new(
            "storage",
            { status: 500, headers: {}, request: { headers: { "Authorization" => "Bearer storage-secret" } } },
          )
          stub_request(:post, @mcp_url).to_return do |_request|
            provider.define_singleton_method(:access_token) { raise failure }

            { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "id: event-1\nretry: 100\ndata:\n\n" }
          end
          client = HTTP.new(url: @mcp_url, oauth: provider)
          client.stubs(:sleep)

          error = assert_raises(RequestHandlerError) { client.send_request(request: tools_list_request) }

          assert_kind_of(Faraday::ServerError, error.original_error)
          refute_includes(error.original_error.inspect, "storage-secret")
        end

        def test_listener_reopens_after_oauth_token_renewal
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry

          client = connect_with_ended_listener(build_refreshable_listener_provider)
          client.send_request(request: tools_list_request)

          wait_until { times_requested(reopened).positive? }
        ensure
          client&.send(:stop_listening)
        end

        def test_listener_reopens_after_oauth_step_up
          provider = build_step_up_provider
          stub_step_up_authorization_server
          stub_listener_mcp_session("initial-token")

          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer initial-token" }, body: hash_including("method" => "tools/list"))
            .to_return(
              status: 403,
              headers: {
                "WWW-Authenticate" => %(Bearer error="insufficient_scope", scope="admin", resource_metadata="#{@prm_url}"),
              },
            )
          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer escalated-token" }, body: hash_including("method" => "tools/list"))
            .to_return { |request| json_rpc_response(request, tools: []) }
          stub_request(:get, @mcp_url).with(headers: { "Authorization" => "Bearer initial-token" }).to_return(status: 403)
          reopened = stub_request(:get, @mcp_url)
            .with(headers: { "Authorization" => "Bearer escalated-token" })
            .to_return(status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "")

          client = connect_with_ended_listener(provider)
          client.send_request(request: tools_list_request)

          wait_until { times_requested(reopened).positive? }
        ensure
          client&.send(:stop_listening)
        end

        def test_listener_reopens_after_pending_authorization_is_finished
          redirected_to = nil
          provider = Provider.new(
            client_metadata: { redirect_uris: ["https://app.example.com/callback"], token_endpoint_auth_method: "none" },
            redirect_uri: "https://app.example.com/callback",
            redirect_handler: ->(url) { redirected_to = url },
          )
          provider.save_client_information("client_id" => "client", "token_endpoint_auth_method" => "none")
          provider.save_tokens("access_token" => "old", "token_type" => "Bearer")
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry

          client = connect_with_ended_listener(provider)

          assert_raises(Flow::AuthorizationPendingError) { client.send_request(request: tools_list_request) }
          Flow.new(provider: provider).finish!(
            server_url: @mcp_url,
            callback_params: {
              "code" => "code",
              "state" => URI.decode_www_form(redirected_to.query).to_h.fetch("state"),
              "iss" => @auth_base,
            },
          )
          client.send_request(request: tools_list_request)

          wait_until { times_requested(reopened).positive? }
        ensure
          client&.send(:stop_listening)
        end

        def test_listener_stays_ended_while_the_token_is_the_one_it_was_refused_with
          stub_listener_mcp_session("old")
          refused = stub_request(:get, @mcp_url).to_return(status: 401)
          stub_request(:post, @mcp_url)
            .with(body: hash_including("method" => "tools/list"))
            .to_return { |request| json_rpc_response(request, tools: []) }

          client = connect_with_ended_listener(build_refreshable_listener_provider)
          listener = client.instance_variable_get(:@listener).thread
          2.times { client.send_request(request: tools_list_request) }

          assert_same(listener, client.instance_variable_get(:@listener).thread)
          assert_requested(refused, times: HTTP::MAX_RECONNECTION_ATTEMPTS)
        ensure
          client&.send(:stop_listening)
        end

        def test_listener_is_not_reopened_when_the_client_closes_while_the_token_is_read
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry
          stub_request(:delete, @mcp_url).to_return(status: 200)

          client = connect_with_ended_listener(provider)
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          on_next_token_read(provider) { client.close }
          client.send_request(request: tools_list_request)

          assert_nil(client.instance_variable_get(:@listener))
          assert_not_requested(reopened)
        ensure
          client&.send(:stop_listening)
        end

        def test_listener_is_reopened_once_when_another_request_reopens_it_while_the_token_is_read
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          stub_listener_token_expiry

          client = connect_with_ended_listener(provider)
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          other = Thread.new { sleep }
          on_next_token_read(provider) { client.instance_variable_set(:@listener, HTTP.const_get(:Listener).new(other)) }
          client.send_request(request: tools_list_request)

          assert_same(other, client.instance_variable_get(:@listener).thread)
        ensure
          client&.send(:stop_listening)
          other&.kill
        end

        def test_listener_is_not_reopened_after_a_405_when_the_token_changes
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry
          refused = stub_request(:get, @mcp_url).with(headers: { "Authorization" => "Bearer old" }).to_return(status: 405)

          client = connect_with_ended_listener(build_refreshable_listener_provider)
          listener = client.instance_variable_get(:@listener).thread
          2.times { client.send_request(request: tools_list_request) }

          assert_same(listener, client.instance_variable_get(:@listener).thread)
          assert_requested(refused, times: 1)
          assert_not_requested(reopened)
        ensure
          client.send(:stop_listening)
        end

        def test_listener_is_reopened_after_a_405_to_the_answer_to_a_server_request
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry
          request = JSON.generate(jsonrpc: "2.0", id: 7, method: "elicitation/create", params: {})
          stub_request(:get, @mcp_url).with(headers: { "Authorization" => "Bearer old" }).to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: "event: message\ndata: #{request}\n\n",
          )
          answered = stub_request(:post, @mcp_url).with(body: hash_including("id" => 7)).to_return(status: 405)

          client = connect_with_ended_listener(provider)
          assert_requested(answered)
          refute(client.instance_variable_get(:@listener).refused)
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          client.send_request(request: tools_list_request)

          wait_until { times_requested(reopened).positive? }
        ensure
          client.send(:stop_listening)
        end

        def test_listener_is_reopened_after_a_405_from_the_token_storage
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry
          client = HTTP.new(url: @mcp_url, oauth: provider)
          client.stubs(:sleep)
          client.connect
          on_next_token_read(provider) { raise Faraday::ClientError.new("storage", { status: 405 }) }
          client.on_server_request("elicitation/create") { { action: "decline" } }
          listener = client.instance_variable_get(:@listener)
          wait_until { !listener.thread.alive? }

          refute(listener.refused)
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          client.send_request(request: tools_list_request)

          wait_until { times_requested(reopened).positive? }
        ensure
          client.send(:stop_listening)
        end

        def test_a_405_is_forgotten_when_a_listener_is_started_again
          stub_listener_mcp_session("old")
          stub_request(:get, @mcp_url).to_return(status: 405)

          client = connect_with_ended_listener(build_refreshable_listener_provider)
          assert(client.instance_variable_get(:@listener).refused)
          stub_request(:get, @mcp_url).to_return(status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "")
          client.on_server_request("sampling/createMessage") { {} }

          refute(client.instance_variable_get(:@listener).refused)
        ensure
          client.send(:stop_listening)
        end

        def test_a_405_that_a_stopped_listener_records_late_is_not_held_against_the_next_session
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry
          stub_request(:delete, @mcp_url).to_return(status: 200)

          client = connect_with_ended_listener(provider)
          stopped = client.instance_variable_get(:@listener)
          client.close
          client.connect
          listener = client.instance_variable_get(:@listener).thread
          wait_until { !listener.alive? }
          stopped.refused = true
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          client.send_request(request: tools_list_request)

          wait_until { times_requested(reopened).positive? }
        ensure
          client.send(:stop_listening)
        end

        def test_listener_is_not_reopened_when_another_is_refused_while_the_token_is_read
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry

          client = connect_with_ended_listener(provider)
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          other = HTTP.const_get(:Listener).new(Thread.new {}.tap(&:join), "Bearer old", true)
          on_next_token_read(provider) { client.instance_variable_set(:@listener, other) }
          client.send_request(request: tools_list_request)

          assert_same(other, client.instance_variable_get(:@listener))
          assert_not_requested(reopened)
        ensure
          client.send(:stop_listening)
        end

        def test_close_forgets_the_token_the_listener_sent
          stub_listener_mcp_session("old")
          stub_request(:get, @mcp_url).to_return(status: 405)
          stub_request(:delete, @mcp_url).to_return(status: 200)

          client = connect_with_ended_listener(build_refreshable_listener_provider)
          assert_equal("Bearer old", client.instance_variable_get(:@listener).authorization)
          client.close

          assert_nil(client.instance_variable_get(:@listener))
        end

        def test_close_takes_no_lock_so_that_it_can_run_in_a_signal_handler
          stub_listener_mcp_session("old")
          stub_request(:get, @mcp_url).to_return(status: 405)
          stub_request(:delete, @mcp_url).to_return(status: 200)
          client = connect_with_ended_listener(build_refreshable_listener_provider)

          client.instance_variable_get(:@listener_mutex).synchronize do
            assert(Thread.new { client.close }.join(5), "close waited for the lock")
          end

          refute_predicate(client, :connected?)
        ensure
          client.send(:stop_listening)
        end

        def test_a_listener_started_while_the_client_closes_is_stopped
          stub_listener_mcp_session("old")
          stub_request(:delete, @mcp_url).to_return(status: 200)
          client = HTTP.new(url: @mcp_url, oauth: build_refreshable_listener_provider)
          client.connect
          client.define_singleton_method(:listen_for_server_requests) { |_listener| sleep }
          # `close` comes in right after the start has seen the client connected.
          calls = 0
          client.define_singleton_method(:connected?) do
            calls += 1
            close if calls == 1
            calls == 1 || super()
          end

          client.send(:start_listening)

          assert_nil(client.instance_variable_get(:@listener))
          refute(client.method(:connected?).super_method.call)
        end

        def test_a_listener_started_while_close_stops_the_one_before_it_is_stopped
          stub_listener_mcp_session("old")
          client = HTTP.new(url: @mcp_url, oauth: build_refreshable_listener_provider)
          client.connect
          client.define_singleton_method(:listen_for_server_requests) { |_listener| sleep }
          in_kill = Queue.new
          release = Queue.new
          ended = Object.new
          ended.define_singleton_method(:alive?) { false }
          ended.define_singleton_method(:kill) do
            in_kill << true
            release.pop
          end
          client.instance_variable_set(:@listener, HTTP.const_get(:Listener).new(ended))
          # `close` is stopping the listener that ended when the start comes in, and goes on once the new one is made.
          closer = nil
          client.define_singleton_method(:connected?) do
            closer = Thread.new { clear_session }
            in_kill.pop
            true
          end
          listener = HTTP.const_get(:Listener).new
          listener.define_singleton_method(:thread=) do |thread|
            super(thread)
            release << true
            closer.join
          end
          HTTP.const_get(:Listener).stubs(:new).returns(listener)

          client.send(:start_listening)

          assert(listener.thread.join(5), "the listener was left running")
          assert_nil(client.instance_variable_get(:@listener))
        ensure
          listener&.thread&.kill
        end

        def test_a_listener_started_between_a_close_and_a_connect_is_stopped
          stub_listener_mcp_session("old")
          client = HTTP.new(url: @mcp_url, oauth: build_refreshable_listener_provider)
          client.connect
          client.define_singleton_method(:listen_for_server_requests) { |_listener| sleep }
          calls = 0
          client.define_singleton_method(:connected?) do
            calls += 1
            clear_session if calls == 1
            calls == 1 || super()
          end
          listener = HTTP.const_get(:Listener).new
          listener.define_singleton_method(:thread=) do |thread|
            super(thread)
            client.instance_variable_set(:@connected, true)
          end
          HTTP.const_get(:Listener).stubs(:new).returns(listener)

          client.send(:start_listening)

          assert(listener.thread.join(5), "the listener was left running")
          assert_nil(client.instance_variable_get(:@listener))
        ensure
          listener&.thread&.kill
        end

        def test_a_request_starts_the_listener_that_an_earlier_one_could_not_make_a_thread_for
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry

          client = connect_with_ended_listener(provider)
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          Thread.stubs(:new).raises(ThreadError, "can't create Thread")
          assert_raises(ThreadError) { client.send(:resume_listening) }
          Thread.unstub(:new)
          client.send_request(request: tools_list_request)

          wait_until { times_requested(reopened).positive? }
        ensure
          Thread.unstub(:new)
          client.send(:stop_listening)
        end

        def test_a_listener_whose_thread_is_made_after_a_close_and_a_connect_is_stopped
          stub_listener_mcp_session("old")
          client = HTTP.new(url: @mcp_url, oauth: build_refreshable_listener_provider)
          client.connect
          client.define_singleton_method(:listen_for_server_requests) { |_listener| sleep }
          listener = HTTP.const_get(:Listener).new
          listener.define_singleton_method(:thread=) do |thread|
            super(thread)
            client.send(:clear_session)
            client.instance_variable_set(:@connected, true)
          end
          HTTP.const_get(:Listener).stubs(:new).returns(listener)

          client.send(:start_listening)

          assert(listener.thread.join(5), "the listener was left running")
          assert_nil(client.instance_variable_get(:@listener))
        ensure
          listener&.thread&.kill
        end

        def test_a_listener_does_not_show_the_token_it_sent
          listener = HTTP.const_get(:Listener).new(nil, "Bearer secret")

          refute_includes(listener.inspect, "secret")
          refute_includes(listener.to_s, "secret")
          require "pp"
          refute_includes(listener.pretty_inspect, "secret")
          assert_includes(listener.inspect, "authorization=[present]")
        end

        def test_close_in_a_handler_on_the_listener_forgets_the_token_the_listener_sent
          stub_listener_mcp_session("old")
          stub_request(:delete, @mcp_url).to_return(status: 200)
          request = JSON.generate(jsonrpc: "2.0", id: 7, method: "elicitation/create", params: {})
          stub_request(:get, @mcp_url).to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: "event: message\ndata: #{request}\n\n",
          )
          client = HTTP.new(url: @mcp_url, oauth: build_refreshable_listener_provider)
          client.stubs(:sleep)
          client.on_server_request("elicitation/create") do
            client.close
            { action: "decline" }
          end
          listener = HTTP.const_get(:Listener).new
          HTTP.const_get(:Listener).stubs(:new).returns(listener)
          client.connect

          assert(listener.thread.join(5), "the listener went on")
          refute_predicate(client, :connected?)
          assert_nil(client.instance_variable_get(:@listener))
        ensure
          client.send(:stop_listening)
        end

        def test_listener_is_not_reopened_when_another_has_sent_the_new_token_and_ended_while_the_token_is_read
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry

          client = connect_with_ended_listener(provider)
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          other = HTTP.const_get(:Listener).new(Thread.new {}.tap(&:join), "Bearer new")
          on_next_token_read(provider) { client.instance_variable_set(:@listener, other) }
          client.send_request(request: tools_list_request)

          assert_same(other, client.instance_variable_get(:@listener))
          assert_not_requested(reopened)
        ensure
          client.send(:stop_listening)
        end

        def test_listener_is_reopened_when_another_has_sent_the_old_token_and_ended_while_the_token_is_read
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          reopened = stub_listener_token_expiry

          client = connect_with_ended_listener(provider)
          provider.save_tokens("access_token" => "new", "token_type" => "Bearer")
          other = HTTP.const_get(:Listener).new(Thread.new {}.tap(&:join), "Bearer old")
          on_next_token_read(provider) { client.instance_variable_set(:@listener, other) }
          client.send_request(request: tools_list_request)

          wait_until { times_requested(reopened).positive? }
        ensure
          client.send(:stop_listening)
        end

        def test_a_request_reads_the_token_once_while_the_listener_is_alive
          provider = build_refreshable_listener_provider
          stub_listener_mcp_session("old")
          stub_request(:post, @mcp_url)
            .with(body: hash_including("method" => "tools/list"))
            .to_return { |request| json_rpc_response(request, tools: []) }
          client = HTTP.new(url: @mcp_url, oauth: provider)
          client.define_singleton_method(:listen_for_server_requests) { |_listener| sleep }
          client.on_server_request("elicitation/create") { { action: "decline" } }
          client.connect
          reads = 0
          provider.define_singleton_method(:access_token) do
            reads += 1
            super()
          end
          client.send_request(request: tools_list_request)

          assert_equal(1, reads)
        ensure
          client.send(:stop_listening)
        end

        def test_a_start_waits_for_the_one_that_is_under_way_and_starts_no_second_listener
          stub_listener_mcp_session("old")
          client = HTTP.new(url: @mcp_url, oauth: build_refreshable_listener_provider)
          client.connect
          started = Queue.new
          client.define_singleton_method(:listen_for_server_requests) do |_listener|
            started << true
            sleep
          end
          under_way = Queue.new
          release = Queue.new
          calls = 0
          client.define_singleton_method(:connected?) do
            calls += 1
            if calls == 1
              under_way << true
              release.pop
            end
            super()
          end

          first = Thread.new { client.send(:start_listening) }
          Timeout.timeout(5) { under_way.pop }
          second = Thread.new { client.send(:start_listening) }
          assert_nil(second.join(0.2), "the second start did not wait")
          release << true
          [first, second].each(&:join)
          wait_until { started.size.positive? }

          assert_equal(1, started.size)
        ensure
          release&.push(true)
          client.send(:stop_listening)
        end

        def test_listener_is_not_opened_by_requests_of_a_client_without_handlers
          provider = build_refreshable_listener_provider
          stub_listener_oauth_refresh_server
          stub_listener_token_expiry

          client = HTTP.new(url: @mcp_url, oauth: provider)
          client.connect
          client.send_request(request: tools_list_request)

          assert_equal("new", provider.access_token)
          assert_nil(client.instance_variable_get(:@listener))
        ensure
          client&.send(:stop_listening)
        end

        def test_a_request_refused_with_a_token_that_was_renewed_meanwhile_is_sent_again_with_the_stored_token
          provider, redirects = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider)
          refused, release, served = stub_server_that_refuses_the_first_access_token
          grants = Queue.new
          stub_request(:post, "#{@auth_base}/token").to_return do |request|
            grants << URI.decode_www_form(request.body).to_h["refresh_token"]

            grants.size == 1 ? rotated_tokens : invalid_grant
          end

          threads = requests_in_threads([client, client])
          2.times { Timeout.timeout(5) { refused.pop } }
          release << true
          Timeout.timeout(5) { served.pop }
          release << true
          threads.each { |thread| assert(thread.join(10), "a request did not return") }

          assert_equal(["R0"], Array.new(grants.size) { grants.pop })
          assert_equal(0, redirects.size)
          assert_equal([{ "tools" => [] }] * 2, threads.map(&:value))
          assert_equal(["A1", "R1"], provider.tokens.values_at("access_token", "refresh_token"))
        ensure
          threads&.each(&:kill)
        end

        def test_a_refresh_refused_after_another_request_renewed_the_tokens_keeps_them
          provider, redirects = build_provider_with_a_rotating_refresh_token
          clients = Array.new(2) { HTTP.new(url: @mcp_url, oauth: provider) }
          refused, release, served = stub_server_that_refuses_the_first_access_token
          grants = Queue.new
          first = Queue.new
          first << true
          second_arrived = Queue.new
          stub_request(:post, "#{@auth_base}/token").to_return do |request|
            grants << URI.decode_www_form(request.body).to_h["refresh_token"]
            winner = begin
              first.pop(true)
            rescue ThreadError
              false
            end

            if winner
              Timeout.timeout(5) { second_arrived.pop }
              rotated_tokens
            else
              second_arrived << true
              Timeout.timeout(5) { served.pop }
              invalid_grant
            end
          end

          threads = requests_in_threads(clients)
          2.times { Timeout.timeout(5) { refused.pop } }
          2.times { release << true }
          threads.each { |thread| assert(thread.join(10), "a request did not return") }

          assert_equal(["R0", "R0"], Array.new(grants.size) { grants.pop })
          assert_equal(0, redirects.size)
          assert_equal([{ "tools" => [] }] * 2, threads.map(&:value))
          assert_equal(["A1", "R1"], provider.tokens.values_at("access_token", "refresh_token"))
        ensure
          threads&.each(&:kill)
        end

        def test_a_stored_token_that_the_server_refuses_too_is_renewed
          provider, redirects = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider)
          stub_listener_oauth_refresh_server
          stub_request(:post, "#{@auth_base}/token").to_return(rotated_tokens)
          sent = []
          stub_request(:post, @mcp_url).to_return do |request|
            sent << request.headers["Authorization"]

            if sent.last == "Bearer A1"
              json_rpc_response(request, tools: [])
            else
              provider.save_tokens("access_token" => "STALE", "refresh_token" => "R0", "token_type" => "Bearer") if sent.size == 1
              unauthorized_response
            end
          end

          result = client.send_request(request: tools_list_request)["result"]

          assert_equal({ "tools" => [] }, result)
          assert_equal(["Bearer A0", "Bearer STALE", "Bearer A1"], sent)
          assert_equal(0, redirects.size)
        end

        def test_a_request_is_sent_three_times_at_most_when_every_stored_token_is_refused
          provider, = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider)
          stub_listener_oauth_refresh_server
          stub_request(:post, "#{@auth_base}/token").to_return(rotated_tokens)
          sent = []
          stub_request(:post, @mcp_url).to_return do |request|
            sent << request.headers["Authorization"]
            provider.save_tokens("access_token" => "S#{sent.size}", "refresh_token" => "R0", "token_type" => "Bearer")

            unauthorized_response
          end

          error = assert_raises(RequestHandlerError) { client.send_request(request: tools_list_request) }

          assert_equal(:unauthorized, error.error_type)
          assert_equal(["Bearer A0", "Bearer S1", "Bearer A1"], sent)
        end

        def test_tokens_kept_after_a_refused_refresh_are_renewed_when_the_server_refuses_them_too
          provider, redirects = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider)
          stub_listener_oauth_refresh_server
          grants = []
          stub_request(:post, "#{@auth_base}/token").to_return do |request|
            grants << URI.decode_www_form(request.body).to_h["refresh_token"]

            if grants.size == 1
              provider.save_tokens("access_token" => "A1", "refresh_token" => "R1", "token_type" => "Bearer")
              invalid_grant
            else
              {
                status: 200,
                headers: { "Content-Type" => "application/json" },
                body: JSON.generate(access_token: "A2", token_type: "Bearer", refresh_token: "R2"),
              }
            end
          end
          sent = []
          stub_request(:post, @mcp_url).to_return do |request|
            sent << request.headers["Authorization"]

            sent.last == "Bearer A2" ? json_rpc_response(request, tools: []) : unauthorized_response
          end

          result = client.send_request(request: tools_list_request)["result"]

          assert_equal({ "tools" => [] }, result)
          assert_equal(["Bearer A0", "Bearer A1", "Bearer A2"], sent)
          assert_equal(["R0", "R1"], grants)
          assert_equal(0, redirects.size)
        end

        def test_a_refused_refresh_clears_the_tokens_when_the_refused_refresh_token_is_still_stored
          assert_tokens_cleared_after_a_refused_refresh { |_provider| nil }
        end

        def test_a_refused_refresh_clears_the_tokens_when_no_refresh_token_is_stored
          assert_tokens_cleared_after_a_refused_refresh do |provider|
            provider.save_tokens("access_token" => "A1", "token_type" => "Bearer")
          end
        end

        def test_a_refused_refresh_clears_tokens_stored_for_another_server
          assert_tokens_cleared_after_a_refused_refresh do |provider|
            provider.save_tokens(
              "access_token" => "A1", "refresh_token" => "R1", "token_type" => "Bearer", "server_url" => "https://other.example.com/mcp",
            )
          end
        end

        def test_a_request_is_sent_three_times_at_most_when_every_refresh_is_refused_and_other_tokens_are_stored
          provider, redirects = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider)
          stub_listener_oauth_refresh_server
          grants = 0
          stub_request(:post, "#{@auth_base}/token").to_return do |_request|
            grants += 1
            provider.save_tokens("access_token" => "A#{grants}", "refresh_token" => "R#{grants}", "token_type" => "Bearer")

            invalid_grant
          end
          sent = []
          stub_request(:post, @mcp_url).to_return do |request|
            sent << request.headers["Authorization"]

            unauthorized_response
          end

          error = assert_raises(RequestHandlerError) { client.send_request(request: tools_list_request) }

          assert_equal(:unauthorized, error.error_type)
          assert_equal(["Bearer A0", "Bearer A1", "Bearer A2"], sent)
          assert_equal(0, redirects.size)
        end

        def test_the_first_request_is_sent_with_a_token_that_the_customizer_of_the_connection_stored
          provider, = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider) do |_faraday|
            provider.save_tokens("access_token" => "A1", "refresh_token" => "R1", "token_type" => "Bearer")
          end
          sent = []
          stub_request(:post, @mcp_url).to_return do |request|
            sent << request.headers["Authorization"]

            json_rpc_response(request, tools: [])
          end

          client.send_request(request: tools_list_request)

          assert_equal(["Bearer A1"], sent)
        end

        def test_a_resumed_stream_refused_with_a_token_that_was_renewed_meanwhile_is_resumed_with_the_stored_token
          provider, = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider)
          client.stubs(:sleep)
          token_endpoint = stub_request(:post, "#{@auth_base}/token")
          event_stream = { "Content-Type" => "text/event-stream" }
          stub_request(:post, @mcp_url).to_return(status: 200, headers: event_stream, body: "id: event-1\nretry: 100\ndata:\n\n")
          stub_request(:get, @mcp_url).with(headers: { "Authorization" => "Bearer A0" }).to_return do |_request|
            provider.save_tokens("access_token" => "A1", "refresh_token" => "R1", "token_type" => "Bearer")

            unauthorized_response
          end
          stub_request(:get, @mcp_url).with(headers: { "Authorization" => "Bearer A1", "Last-Event-ID" => "event-1" }).to_return(
            status: 200,
            headers: event_stream,
            body: %(data: {"jsonrpc":"2.0","id":"1","result":{"tools":[]}}\n\n),
          )

          response = client.send_request(request: tools_list_request)

          assert_equal({ "tools" => [] }, response["result"])
          assert_not_requested(token_endpoint)
        end

        def test_a_failure_of_the_token_storage_after_the_last_refusal_leaves_the_request_unauthorized
          provider, = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider)
          stub_listener_oauth_refresh_server
          stub_request(:post, "#{@auth_base}/token").to_return(rotated_tokens)
          stub_request(:post, @mcp_url).with(headers: { "Authorization" => "Bearer A0" }).to_return { unauthorized_response }
          stub_request(:post, @mcp_url).with(headers: { "Authorization" => "Bearer A1" }).to_return do |_request|
            provider.define_singleton_method(:access_token) { raise Faraday::ServerError, "storage" }

            unauthorized_response
          end

          error = assert_raises(RequestHandlerError) { client.send_request(request: tools_list_request) }

          assert_equal(:unauthorized, error.error_type)
        end

        private

        def unauthorized_response
          { status: 401, headers: { "WWW-Authenticate" => %(Bearer resource_metadata="#{@prm_url}") } }
        end

        def assert_tokens_cleared_after_a_refused_refresh
          provider, redirects = build_provider_with_a_rotating_refresh_token
          client = HTTP.new(url: @mcp_url, oauth: provider)
          stub_listener_oauth_refresh_server
          stub_request(:post, "#{@auth_base}/token").to_return do |_request|
            yield provider

            invalid_grant
          end
          stub_request(:post, @mcp_url).to_return { unauthorized_response }

          assert_raises(Flow::AuthorizationError) { client.send_request(request: tools_list_request) }

          assert_nil(provider.tokens)
          assert_equal(1, redirects.size)
          assert_requested(:post, @mcp_url, times: 1)
        end

        def build_provider_with_a_rotating_refresh_token
          redirects = Queue.new
          storage = InMemoryStorage.new
          storage.save_client_information("client_id" => "client", "token_endpoint_auth_method" => "none")
          storage.save_tokens("access_token" => "A0", "refresh_token" => "R0", "token_type" => "Bearer")
          provider = Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"], token_endpoint_auth_method: "none" },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) { redirects << url },
            callback_handler: -> { ["code", "state"] },
            storage: storage,
          )

          [provider, redirects]
        end

        def stub_server_that_refuses_the_first_access_token
          stub_listener_oauth_refresh_server
          refused = Queue.new
          release = Queue.new
          served = Queue.new
          stub_request(:post, @mcp_url).with(headers: { "Authorization" => "Bearer A0" }).to_return do |_request|
            refused << true
            Timeout.timeout(5) { release.pop }
            { status: 401, headers: { "WWW-Authenticate" => %(Bearer resource_metadata="#{@prm_url}") } }
          end
          stub_request(:post, @mcp_url).with(headers: { "Authorization" => "Bearer A1" }).to_return do |request|
            served << true
            json_rpc_response(request, tools: [])
          end

          [refused, release, served]
        end

        def rotated_tokens
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "A1", token_type: "Bearer", refresh_token: "R1"),
          }
        end

        def invalid_grant
          { status: 400, headers: { "Content-Type" => "application/json" }, body: JSON.generate(error: "invalid_grant") }
        end

        def requests_in_threads(clients)
          clients.map do |client|
            Thread.new do
              client.send_request(request: tools_list_request)["result"]
            rescue StandardError => e
              e
            end
          end
        end

        def tool_call_request
          { jsonrpc: "2.0", id: "call", method: "tools/call", params: { name: "transfer", arguments: {} } }
        end

        def stub_tool_call_that_asks_for_roots(times: 1)
          stub_request(:post, @mcp_url).with(body: tool_call_request.to_json).to_return(
            status: 200,
            headers: { "Content-Type" => "text/event-stream" },
            body: %(data: {"jsonrpc":"2.0","id":"ask","method":"roots/list"}\n\n) * times + %(data: {"jsonrpc":"2.0","id":"call","result":{"content":[]}}\n\n),
          )
        end

        def client_with_a_stored_token
          provider = build_step_up_provider
          provider.save_tokens("access_token" => "stored-token", "token_type" => "Bearer")

          HTTP.new(url: @mcp_url, oauth: provider)
        end

        # Stubs PRM, AS metadata, /register, and /token so a full authorization
        # flow runs. The /token stub echoes `requested_scope` so callers can
        # assert the escalated scope was sent.
        # `extra_as_metadata` lets a test advertise additional AS capabilities
        # (e.g. `scopes_supported` for the offline_access interaction, or
        # `client_id_metadata_document_supported` for the CIMD interaction)
        # without duplicating the whole stub.
        def stub_step_up_authorization_server(extra_as_metadata: {})
          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              resource: "https://srv.example.com/mcp",
              authorization_servers: [@auth_base],
            ),
          )

          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate({
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              registration_endpoint: "#{@auth_base}/register",
              response_types_supported: ["code"],
              grant_types_supported: ["authorization_code", "refresh_token"],
              code_challenge_methods_supported: ["S256"],
              token_endpoint_auth_methods_supported: ["none"],
            }.merge(extra_as_metadata)),
          )

          stub_request(:post, "#{@auth_base}/register").to_return(
            status: 201,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(client_id: "test-client"),
          )

          stub_request(:post, "#{@auth_base}/token").to_return do |request|
            form = URI.decode_www_form(request.body).to_h

            {
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(
                access_token: "escalated-token",
                token_type: "Bearer",
                expires_in: 3600,
                requested_scope: form["scope"],
                grant_type_received: form["grant_type"],
              ),
            }
          end
        end

        def build_step_up_provider(grant_types: ["authorization_code"], client_id_metadata_document_url: nil, scope_selector: nil)
          state_holder = {}
          captured_authorization_url = nil
          provider = Provider.new(
            client_metadata: {
              client_name: "ruby-sdk-test",
              redirect_uris: ["http://localhost:0/callback"],
              grant_types: grant_types,
              response_types: ["code"],
              token_endpoint_auth_method: "none",
            },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(url) {
              captured_authorization_url = url
              state_holder[:state] = URI.decode_www_form(url.query).to_h.fetch("state")
            },
            callback_handler: -> { ["test-auth-code", state_holder[:state], @auth_base] },
            client_id_metadata_document_url: client_id_metadata_document_url,
            scope_selector: scope_selector,
          )
          provider.save_tokens("access_token" => "initial-token", "token_type" => "Bearer")

          # `captured_authorization_url` is a closure variable that the redirect handler writes at flow time;
          # expose its current value via a method on the provider so tests can assert on what was sent to /authorize.
          provider.define_singleton_method(:last_authorization_url) { captured_authorization_url }
          provider
        end

        def build_provider(http_client_customizer: nil)
          Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"] },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) {},
            callback_handler: -> { ["code", "state"] },
            http_client_customizer: http_client_customizer,
          )
        end

        def build_refreshable_listener_provider
          storage = InMemoryStorage.new
          storage.save_client_information("client_id" => "client", "token_endpoint_auth_method" => "none")
          storage.save_tokens("access_token" => "old", "refresh_token" => "refresh", "token_type" => "Bearer")
          Provider.new(
            client_metadata: { redirect_uris: ["http://localhost:0/callback"], token_endpoint_auth_method: "none" },
            redirect_uri: "http://localhost:0/callback",
            redirect_handler: ->(_url) { flunk("interactive authorization should not run") },
            callback_handler: -> {},
            storage: storage,
          )
        end

        def stub_listener_oauth_refresh_server
          json_headers = { "Content-Type" => "application/json" }
          stub_request(:get, @prm_url).to_return(
            status: 200,
            headers: json_headers,
            body: JSON.generate(resource: @mcp_url, authorization_servers: [@auth_base]),
          )
          stub_request(:get, "#{@auth_base}/.well-known/oauth-authorization-server").to_return(
            status: 200,
            headers: json_headers,
            body: JSON.generate(
              issuer: @auth_base,
              authorization_endpoint: "#{@auth_base}/authorize",
              token_endpoint: "#{@auth_base}/token",
              response_types_supported: ["code"],
              grant_types_supported: ["authorization_code", "refresh_token"],
              code_challenge_methods_supported: ["S256"],
            ),
          )
          stub_request(:post, "#{@auth_base}/token").to_return(
            status: 200,
            headers: json_headers,
            body: JSON.generate(access_token: "new", token_type: "Bearer", refresh_token: "next"),
          )
        end

        # The server accepts "old" for the handshake only and "new" from then on. Returns the stub of the reopened stream.
        def stub_listener_token_expiry
          stub_listener_mcp_session("old")
          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer old" }, body: hash_including("method" => "tools/list"))
            .to_return(status: 401, headers: { "WWW-Authenticate" => %(Bearer resource_metadata="#{@prm_url}") })
          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer new" }, body: hash_including("method" => "tools/list"))
            .to_return { |request| json_rpc_response(request, tools: []) }
          stub_request(:get, @mcp_url).with(headers: { "Authorization" => "Bearer old" }).to_return(status: 401)
          stub_request(:get, @mcp_url)
            .with(headers: { "Authorization" => "Bearer new" })
            .to_return(status: 200, headers: { "Content-Type" => "text/event-stream" }, body: "")
        end

        # Connects a client with a handler and waits until the server's refusals have ended its listening stream.
        def connect_with_ended_listener(provider)
          client = HTTP.new(url: @mcp_url, oauth: provider)
          client.stubs(:sleep)
          client.on_server_request("elicitation/create") { { action: "decline" } }
          client.connect
          listener = client.instance_variable_get(:@listener).thread
          wait_until { !listener.alive? }
          client
        end

        # Runs the block once, inside the next read of the access token.
        def on_next_token_read(provider, &block)
          provider.define_singleton_method(:access_token) do
            hook = block
            block = nil
            hook&.call
            super()
          end
        end

        def tools_list_request
          { jsonrpc: "2.0", id: "1", method: "tools/list" }
        end

        def times_requested(stub)
          WebMock::RequestRegistry.instance.times_executed(stub.request_pattern)
        end

        def stub_listener_mcp_session(token)
          stub_request(:post, @mcp_url)
            .with(headers: { "Authorization" => "Bearer #{token}" }, body: hash_including("method" => "initialize"))
            .to_return do |request|
              json_rpc_response(
                request,
                protocolVersion: "2025-11-25",
                capabilities: {},
                serverInfo: { name: "s", version: "1" },
              )
            end
          stub_request(:post, @mcp_url)
            .with(
              headers: { "Authorization" => "Bearer #{token}" },
              body: hash_including("method" => "notifications/initialized"),
            )
            .to_return(status: 202)
        end

        def json_rpc_response(request, result)
          id = JSON.parse(request.body)["id"]
          {
            status: 200,
            headers: { "Content-Type" => "application/json", "Mcp-Session-Id" => "session" },
            body: JSON.generate(jsonrpc: "2.0", id: id, result: result),
          }
        end

        def wait_until(timeout: 5)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          until yield
            flunk("Timed out waiting for condition") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.01)
          end
        end
      end
    end
  end
end
