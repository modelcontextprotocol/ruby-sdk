# frozen_string_literal: true

require "test_helper"
require "webmock/minitest"
require "faraday"
require "mcp/client/oauth"

module MCP
  class Client
    module OAuth
      class IDJAGTokenExchangeTest < Minitest::Test
        def setup
          WebMock.enable!
          @token_endpoint = "https://idp.example.com/token"
        end

        def teardown
          WebMock.reset!
        end

        def request_exchange
          IDJAGTokenExchange.request(
            token_endpoint: @token_endpoint,
            id_token: "idp-id-token",
            client_id: "idp-client",
            audience: "https://auth.example.com",
            resource: "https://srv.example.com/mcp",
          )
        end

        def test_request_sends_rfc8693_token_exchange_parameters
          stub_request(:post, @token_endpoint).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              access_token: "id-jag-assertion",
              issued_token_type: "urn:ietf:params:oauth:token-type:id-jag",
              token_type: "N_A",
            ),
          )

          assertion = request_exchange

          assert_equal("id-jag-assertion", assertion)
          assert_requested(:post, @token_endpoint) do |req|
            form = URI.decode_www_form(req.body).to_h
            form["grant_type"] == "urn:ietf:params:oauth:grant-type:token-exchange" &&
              form["subject_token"] == "idp-id-token" &&
              form["subject_token_type"] == "urn:ietf:params:oauth:token-type:id_token" &&
              form["requested_token_type"] == "urn:ietf:params:oauth:token-type:id-jag" &&
              form["audience"] == "https://auth.example.com" &&
              form["resource"] == "https://srv.example.com/mcp" &&
              form["client_id"] == "idp-client"
          end
        end

        def test_request_refuses_a_token_endpoint_that_is_not_https_before_sending_the_id_token
          @token_endpoint = "http://idp.example.com/token"
          stub_request(:post, @token_endpoint).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "id-jag-assertion", issued_token_type: "urn:ietf:params:oauth:token-type:id-jag"),
          )

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }
          assert_match(/not over HTTPS/, error.message)
          assert_not_requested(:post, @token_endpoint)
        end

        def test_request_keeps_the_userinfo_and_query_of_the_token_endpoint_out_of_the_https_refusal
          @token_endpoint = "http://idp-user:secret-password@idp.example.com/token?api_key=secret-key"

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }

          assert_includes(error.message, 'Token exchange endpoint "http://idp.example.com/token" is not over HTTPS')
          refute_match(/secret|idp-user/, error.message)
        end

        def test_request_keeps_the_userinfo_and_query_of_the_token_endpoint_out_of_a_failed_request
          @token_endpoint = "https://idp-user:secret-password@idp.example.com/token?api_key=secret-key"
          stub_request(:post, %r{idp\.example\.com(:443)?/token}).to_raise(Faraday::ConnectionFailed.new("connection refused"))

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }

          assert_includes(error.message, "Token exchange request to https://idp.example.com/token failed: Faraday::ConnectionFailed")
          refute_match(/secret|idp-user/, error.message)
        end

        def test_request_reports_a_status_error_without_the_url_that_faraday_puts_in_its_message
          # With a `raise_error` middleware Faraday builds the message from the request URL, userinfo and query included.
          @token_endpoint = "https://idp-user:secret-password@idp.example.com/token?api_key=secret-key"
          stub_request(:post, %r{idp\.example\.com(:443)?/token}).to_return(status: 400, body: "{}")
          http_client = Faraday.new { |faraday| faraday.response(:raise_error) }

          error = assert_raises(IDJAGTokenExchange::ExchangeError) do
            IDJAGTokenExchange.request(
              token_endpoint: @token_endpoint,
              id_token: "idp-id-token",
              client_id: "idp-client",
              audience: "https://auth.example.com",
              resource: "https://srv.example.com/mcp",
              http_client: http_client,
            )
          end

          assert_equal("Token exchange request to https://idp.example.com/token failed: Faraday::BadRequestError (HTTP 400).", error.message)
        end

        def test_request_does_not_echo_a_token_endpoint_that_is_not_a_url
          @token_endpoint = "http://idp.example.com/token secret-key"

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }

          assert_includes(error.message, "[unparseable URL]")
          refute_includes(error.message, "secret-key")
        end

        def test_request_allows_http_on_a_loopback_token_endpoint
          @token_endpoint = "http://127.0.0.1:8080/token"
          stub_request(:post, @token_endpoint).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(access_token: "id-jag-assertion", issued_token_type: "urn:ietf:params:oauth:token-type:id-jag"),
          )

          assert_equal("id-jag-assertion", request_exchange)
        end

        def test_request_rejects_response_without_id_jag_token_type
          # A plain access token is not an ID-JAG; presenting it as a
          # jwt-bearer assertion would fail confusingly downstream.
          stub_request(:post, @token_endpoint).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              access_token: "ordinary-token",
              issued_token_type: "urn:ietf:params:oauth:token-type:access_token",
            ),
          )

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }
          assert_match(/did not issue an ID-JAG/, error.message)
          assert_includes(error.message, 'got "urn:ietf:params:oauth:token-type:access_token"')
        end

        def test_request_names_what_is_not_a_registered_token_type_by_its_class
          prefix = "urn:ietf:params:oauth:token-type:"
          string = "a value of class String, withheld"
          {
            { "access_token" => "marker-nested-assertion" } => "a value of class Hash, withheld",
            ["marker-listed-assertion"] => "a value of class Array, withheld",
            "marker-misplaced-assertion" => string,
            "urn:marker-assertion-after-another-prefix" => string,
            "#{prefix}marker" => string,
            "#{prefix}jwt.marker" => string,
            "#{prefix}jwt\nmarker" => string,
            "URN:IETF:PARAMS:OAUTH:TOKEN-TYPE:JWT-MARKER" => string,
            prefix => string,
            nil => "none",
          }.each do |issued_token_type, reported|
            stub_request(:post, @token_endpoint).to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(access_token: "ordinary-token", issued_token_type: issued_token_type),
            )

            error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }

            assert_includes(error.message, "got #{reported})")
            refute_includes(error.message.downcase, "marker")
          end
        end

        def test_request_names_a_token_type_that_is_not_valid_utf8_by_its_class
          # `JSON.parse` lets such a String through, and it must not turn the report into another error.
          stub_request(:post, @token_endpoint).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: "{\"access_token\":\"ordinary-token\",\"issued_token_type\":\"urn:ietf:params:oauth:token-type:jwt\xFF\"}".b,
          )

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }

          assert_includes(error.message, "got a value of class String, withheld)")
        end

        def test_request_reports_each_registered_token_type
          ["access_token", "refresh_token", "id_token", "saml1", "saml2", "jwt"].each do |name|
            issued_token_type = "urn:ietf:params:oauth:token-type:#{name}"
            stub_request(:post, @token_endpoint).to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: JSON.generate(access_token: "ordinary-token", issued_token_type: issued_token_type),
            )

            error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }

            assert_includes(error.message, "got #{issued_token_type.inspect})")
          end
        end

        def test_request_rejects_missing_access_token
          stub_request(:post, @token_endpoint).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(issued_token_type: "urn:ietf:params:oauth:token-type:id-jag"),
          )

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }
          assert_match(/missing `access_token`/, error.message)
        end

        def test_request_raises_on_non_2xx_response
          stub_request(:post, @token_endpoint).to_return(status: 400, body: JSON.generate(error: "invalid_grant"))

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }
          assert_match(/status 400/, error.message)
        end

        def test_request_redacts_the_request_from_the_error_a_middleware_of_the_given_client_retains
          stub_request(:post, @token_endpoint).to_return(status: 500, body: "")
          http_client = Faraday.new { |faraday| faraday.response(:raise_error) }

          error = assert_raises(IDJAGTokenExchange::ExchangeError) do
            IDJAGTokenExchange.request(
              token_endpoint: @token_endpoint,
              id_token: "idp-id-token",
              client_id: "idp-client",
              audience: "https://auth.example.com",
              resource: "https://srv.example.com/mcp",
              http_client: http_client,
            )
          end

          assert_kind_of(Faraday::ServerError, error.cause)
          assert_equal("[redacted]", error.cause.response[:request][:body])
          refute_includes(error.cause.inspect, "idp-id-token")
        end

        def test_request_keeps_the_userinfo_and_query_of_the_endpoint_out_of_the_error_and_its_cause
          stub_request(:post, "https://idp.example.com/token?key=endpoint-secret").to_return(status: 500, body: "")

          error = assert_raises(IDJAGTokenExchange::ExchangeError) do
            IDJAGTokenExchange.request(
              token_endpoint: "https://user:endpoint-secret@idp.example.com/token?key=endpoint-secret",
              id_token: "idp-id-token",
              client_id: "idp-client",
              audience: "https://auth.example.com",
              resource: "https://srv.example.com/mcp",
              http_client: Faraday.new { |faraday| faraday.response(:raise_error) },
            )
          end

          assert_equal("Token exchange request to https://idp.example.com/token failed: Faraday::ServerError (HTTP 500).", error.message)
          assert_nil(error.cause.cause)
          refute_includes(error.full_message(highlight: false) + error.cause.inspect, "endpoint-secret")
        end

        def test_request_raises_on_unparseable_response
          stub_request(:post, @token_endpoint).to_return(status: 200, body: "not json")

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }
          assert_match(/Failed to parse/, error.message)
        end

        def test_request_does_not_quote_a_response_that_is_not_json
          stub_request(:post, @token_endpoint).to_return(
            status: 200,
            body: %({"issued_token_type":"#{IDJAGTokenExchange::ID_JAG_TOKEN_TYPE}","access_token":issued-marker-assertion}),
          )

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }

          assert_equal("Failed to parse token exchange response: the body is not valid JSON.", error.message)
          assert_nil(error.cause)
          refute_includes(error.full_message, "issued-marker-assertion")
        end

        def test_request_raises_on_non_object_json_response
          stub_request(:post, @token_endpoint).to_return(status: 200, body: "[]")

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }
          assert_match(/not a JSON object/, error.message)
        end

        def test_request_refuses_a_response_body_over_the_cap
          stub_request(:post, @token_endpoint).to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: "a" * (4 * 1024 * 1024 + 1),
          )

          error = assert_raises(IDJAGTokenExchange::ExchangeError) { request_exchange }
          assert_match(/exceeds \d+ bytes/, error.message)
        end
      end
    end
  end
end
