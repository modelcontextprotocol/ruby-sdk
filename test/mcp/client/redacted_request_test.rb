# frozen_string_literal: true

require "test_helper"
require "faraday"
require "mcp/client/oauth"
require "mcp/client/redacted_request"

module MCP
  class Client
    class RedactedRequestTest < Minitest::Test
      def test_request_redacted_replaces_the_error_by_one_without_the_credentials_and_keeps_the_rest
        error = status_error
        error.set_backtrace(["middleware.rb:1"])

        replacement = RedactedRequest.request_redacted(error)

        assert_instance_of(Faraday::ClientError, replacement)
        assert_equal("the server responded with status 400", replacement.message)
        assert_equal(["middleware.rb:1"], replacement.backtrace)
        assert_equal(400, replacement.response_status)
        request = replacement.response[:request]
        assert_equal(:post, request[:method])
        assert_equal(URI("https://as.example.com/token"), request[:url])
        assert_equal("/token", request[:url_path])
        assert_equal("[redacted]", request[:params])
        assert_equal("[redacted]", request[:headers]["Authorization"])
        assert_equal("application/x-www-form-urlencoded", request[:headers]["Content-Type"])
        assert_equal("[redacted]", request[:body])
        refute_includes(replacement.inspect + replacement.message, "the-secret")
        assert_equal("refresh_token=the-secret", error.response[:request][:body])
      end

      def test_headers_redacted_leaves_the_body
        error = status_error

        assert_same(error, RedactedRequest.headers_redacted(error, []))

        assert_equal("[redacted]", error.response[:request][:headers]["Authorization"])
        assert_equal("refresh_token=the-secret", error.response[:request][:body])
      end

      def test_url_redacted_replaces_an_error_whose_message_quotes_the_url_and_keeps_the_rest
        error = status_error
        error.set_backtrace(["middleware.rb:1"])

        replacement = RedactedRequest.url_redacted(error)

        assert_instance_of(Faraday::ClientError, replacement)
        assert_equal("the server responded with status 400 for POST https://as.example.com/token", replacement.message)
        assert_equal(["middleware.rb:1"], replacement.backtrace)
        assert_equal(400, replacement.response[:status])
        assert_equal('{"error":"invalid_grant"}', replacement.response[:body])
        request = replacement.response[:request]
        assert_equal(URI("https://as.example.com/token"), request[:url])
        assert_equal("/token", request[:url_path])
        assert_equal("[redacted]", request[:params])
        assert_equal("refresh_token=the-secret", request[:body])
        assert_equal(URI("https://user:the-secret@as.example.com/token?key=the-secret"), error.response[:request][:url])
      end

      def test_url_redacted_redacts_in_place_when_the_message_does_not_quote_the_url
        hash_error = Faraday::ClientError.new("refused", status_error.response)
        env = Faraday::Env.from(
          status: 200,
          url: URI("https://as.example.com/token?key=the-secret#the-secret"),
          request_headers: Faraday::Utils::Headers.new,
        )
        env_error = Faraday::ParsingError.new(JSON::ParserError.new("unexpected token"), Faraday::Response.new(env))

        assert_same(hash_error, RedactedRequest.url_redacted(hash_error))
        assert_same(env_error, RedactedRequest.url_redacted(env_error))

        assert_equal(URI("https://as.example.com/token"), hash_error.response[:request][:url])
        assert_equal("[redacted]", hash_error.response[:request][:params])
        assert_equal(URI("https://as.example.com/token"), env_error.response.env.url)
        refute_includes(env_error.inspect, "the-secret")
      end

      def test_url_redacted_replaces_an_error_that_cannot_be_modified
        error = Faraday::ClientError.new("refused", status_error.response)
        error.response[:request].freeze
        error.response.freeze

        replacement = RedactedRequest.url_redacted(error)

        refute_same(error, replacement)
        assert_equal("refused", replacement.message)
        assert_equal(400, replacement.response[:status])
        assert_equal(URI("https://as.example.com/token"), replacement.response[:request][:url])
        assert_equal("[redacted]", replacement.response[:request][:params])
      end

      def test_url_redacted_returns_an_error_whose_url_has_nothing_to_remove_as_it_is
        url = URI("https://as.example.com/token")
        with_url = Faraday::ServerError.new("failed for #{url}", { status: 500, request: { url: url, params: nil } })

        [with_url, Faraday::ServerError.new("failed", { status: 500 }), Faraday::ConnectionFailed.new("refused")].each do |error|
          assert_same(error, RedactedRequest.url_redacted(error))
        end
        assert_same(url, with_url.response[:request][:url])
      end

      def test_peer_text_redacted_replaces_an_error_whose_text_the_peer_may_have_written
        [
          Net::HTTPBadResponse.new("wrong status line: \"POST /mcp?key=the-secret HTTP/1.1\""),
          RuntimeError.new("no answer from https://as.example.com/token?key=the-secret"),
          status_error,
        ].each do |rescued|
          error = raised_while_handling(rescued) { raise Faraday::ConnectionFailed, rescued }
          assert_includes(error.message, "the-secret")

          replacement = RedactedRequest.peer_text_redacted(error)

          assert_instance_of(Faraday::ConnectionFailed, replacement)
          assert_equal("the request failed (#{rescued.class.name})", replacement.message)
          assert_equal(error.backtrace, replacement.backtrace)
          assert_nil(replacement.response)
          assert_nil(replacement.cause)
          assert_nil(replacement.wrapped_exception)
          refute_includes(replacement.inspect + replacement.full_message, "the-secret")
        end
      end

      def test_peer_text_redacted_returns_a_local_failure_as_it_is
        {
          Faraday::ConnectionFailed => Errno::ECONNREFUSED.new("connect(2) for 127.0.0.1:9"),
          Faraday::SSLError => OpenSSL::SSL::SSLError.new("SSL_connect returned=1 errno=0 state=error: certificate verify failed"),
          Faraday::TimeoutError => Net::ReadTimeout.new,
        }.each do |error_class, reason|
          error = raised_while_handling(reason) { raise error_class, reason }

          assert_same(error, RedactedRequest.peer_text_redacted(error))
          assert_equal(reason.message, error.message)
          assert_same(reason, error.wrapped_exception)
        end
      end

      def test_peer_text_redacted_returns_an_error_with_a_response_or_a_text_of_its_own_as_it_is
        [
          Faraday::ConnectionFailed.new("refused"),
          Faraday::TimeoutError.new,
          Faraday::ParsingError.new(JSON::ParserError.new("unexpected token"), { status: 200 }),
          status_error,
        ].each do |error|
          assert_same(error, RedactedRequest.peer_text_redacted(error))
        end
      end

      def test_request_redacted_replaces_an_error_that_retains_the_env_or_a_response
        env = Faraday::Env.from(
          status: 500,
          method: :post,
          url: URI("https://user:the-secret@as.example.com/token?key=the-secret"),
          request_headers: Faraday::Utils::Headers.new("Authorization" => "Basic the-secret"),
          request_body: "refresh_token=the-secret",
          response_body: "the-secret is not valid",
        )
        errors = [env, Faraday::Response.new(env)].map { |response| Faraday::ServerError.new("failed for #{env.url}", response) }
        env.freeze

        errors.each do |error|
          replacement = RedactedRequest.request_redacted(error)


          assert_instance_of(Faraday::ServerError, replacement)
          assert_equal(500, replacement.response_status)
          assert_equal(URI("https://as.example.com/token"), replacement.response[:request][:url])
          refute_includes(replacement.inspect + replacement.message, "the-secret")
        end
      end

      def test_request_redacted_leaves_out_the_body_of_the_response
        [
          Faraday::ParsingError.new(JSON::ParserError.new("unexpected token"), { status: 200, body: '{"access_token":"the-secret"}' }),
          Faraday::ClientError.new("refused", { status: 400, body: "Invalid refresh_token=the-secret" }),
        ].each do |error|
          replacement = RedactedRequest.request_redacted(error)

          assert_equal(error.response_status, replacement.response_status)
          assert_nil(replacement.response_body)
          refute_includes(replacement.inspect, "the-secret")
          assert_includes(error.response_body, "the-secret")
        end
      end

      def test_request_redacted_keeps_the_response_of_a_request_whose_url_does_not_parse
        error = Faraday::ServerError.new("failed", { status: 500, request: { url: "https://user:the-secret@bad host/token" } })

        replacement = RedactedRequest.request_redacted(error)

        assert_equal(500, replacement.response_status)
        assert_equal("[unparseable URL]", replacement.response[:request][:url])
      end

      def test_request_redacted_does_not_raise_for_a_class_that_freezes_its_errors_or_a_response_without_a_status
        freezing_class = Class.new(Faraday::ServerError) do
          def initialize(message, response)
            super
            freeze if message.start_with?("the server responded")
          end
        end
        freezing = freezing_class.new("failed", status_error.response)
        freezing.set_backtrace(["middleware.rb:1"])
        without_status = Struct.new(:request_headers).new({ "Authorization" => "Basic the-secret" })

        [freezing, Faraday::ServerError.new("failed", without_status)].each do |error|
          replacement = RedactedRequest.request_redacted(error)

          assert_kind_of(Faraday::Error, replacement)
          refute_includes(replacement.inspect + replacement.message, "the-secret")
        end
      end

      def test_request_redacted_replaces_an_error_whose_cause_or_wrapped_exception_retains_the_request
        caused = begin
          begin
            raise status_error
          rescue Faraday::Error
            raise Faraday::ConnectionFailed, "gave up on https://user:the-secret@as.example.com/token"
          end
        rescue Faraday::Error => e
          e
        end

        [caused, Faraday::ConnectionFailed.new(status_error)].each do |error|
          replacement = RedactedRequest.request_redacted(error)

          assert_instance_of(Faraday::ConnectionFailed, replacement)
          assert_equal("the request failed", replacement.message)
          assert_nil(replacement.cause)
          assert_nil(replacement.wrapped_exception)
        end
      end

      def test_request_redacted_keeps_the_reason_of_an_error_without_a_response_raised_while_another_is_handled
        {
          Faraday::ConnectionFailed => EOFError.new("end of file reached"),
          Faraday::SSLError => OpenSSL::SSL::SSLError.new("SSL_connect returned=1 errno=0 state=error: certificate verify failed"),
          Faraday::TimeoutError => Timeout::Error.new("execution expired"),
        }.each do |error_class, reason|
          error = raised_while_handling(status_error) { raise error_class, raised_while_handling(status_error) { raise reason } }

          replacement = RedactedRequest.request_redacted(error)

          assert_instance_of(error_class, replacement)
          assert_equal(reason.message, replacement.message)
          assert_equal(error.backtrace, replacement.backtrace)
          assert_nil(replacement.response)
          assert_nil(replacement.cause)
          assert_nil(replacement.wrapped_exception)
          refute_includes(replacement.inspect + replacement.full_message, "the-secret")
        end
      end

      def test_request_redacted_keeps_no_reason_that_the_peer_may_have_written
        [
          Net::HTTPBadResponse.new("wrong status line: \"refresh_token=the-secret\""),
          RuntimeError.new("no answer from https://user:the-secret@as.example.com/token?key=the-secret"),
          "gave up on https://as.example.com/token?key=the-secret",
        ].each do |rescued|
          error = raised_while_handling(status_error) do
            raise Faraday::ConnectionFailed, rescued.is_a?(String) ? rescued : raised_while_handling(status_error) { raise rescued }
          end

          replacement = RedactedRequest.request_redacted(error)

          assert_equal("the request failed", replacement.message)
          refute_includes(replacement.inspect + replacement.full_message, "the-secret")
        end
      end

      def test_request_redacted_keeps_a_bounded_part_of_a_long_reason
        reason = Errno::ECONNREFUSED.new("a" * 5_000)
        error = raised_while_handling(status_error) { raise Faraday::ConnectionFailed, raised_while_handling(status_error) { raise reason } }

        assert_equal(reason.message[0, 512], RedactedRequest.request_redacted(error).message)
      end

      def test_request_redacted_keeps_the_status_when_the_class_of_the_error_takes_other_arguments
        error_class = Class.new(Faraday::ClientError) do
          class << self
            def name
              "TokenError"
            end
          end

          def initialize(response:)
            super("refused", response)
          end
        end

        replacement = RedactedRequest.request_redacted(error_class.new(response: status_error.response))

        assert_instance_of(Faraday::ClientError, replacement)
        assert_equal("TokenError: the server responded with status 400", replacement.message)
        assert_equal(400, replacement.response_status)
        refute_includes(replacement.inspect, "the-secret")
      end

      def test_headers_redacted_replaces_an_error_that_cannot_be_modified
        # A `FrozenError` prints the Hash it could not modify, the request included.
        error = status_error
        error.set_backtrace(["middleware.rb:1"])
        error.response[:request][:headers]["X-Api-Key"] = "the-secret"
        error.response[:request][:headers].freeze
        error.response[:request].freeze
        error.response.freeze

        replacement = RedactedRequest.headers_redacted(error, ["X-Api-Key"])

        refute_same(error, replacement)
        assert_instance_of(Faraday::ClientError, replacement)
        assert_equal(error.message, replacement.message)
        assert_equal(["middleware.rb:1"], replacement.backtrace)
        assert_equal(400, replacement.response[:status])
        assert_equal('{"error":"invalid_grant"}', replacement.response[:body])
        assert_equal(["[redacted]", "[redacted]"], replacement.response[:request][:headers].values_at("Authorization", "X-Api-Key"))
        assert_equal("Basic the-secret", error.response[:request][:headers]["Authorization"])
      end

      def test_headers_redacted_covers_an_error_that_retains_the_env
        env = Faraday::Env.from(status: 500, request_headers: Faraday::Utils::Headers.new("Authorization" => "Bearer the-secret"))
        error = Faraday::ServerError.new("failed", env)

        assert_same(error, RedactedRequest.headers_redacted(error, []))
        refute_includes(error.inspect, "the-secret")
      end

      def test_headers_redacted_keeps_the_status_of_an_env_that_cannot_be_modified
        env = Faraday::Env.from(status: 401, request_headers: Faraday::Utils::Headers.new("Authorization" => "Bearer the-secret"))
        error = Faraday::UnauthorizedError.new("failed", env)
        error.response.request_headers.freeze
        error.response.freeze

        replacement = RedactedRequest.headers_redacted(error, [])

        refute_same(error, replacement)
        assert_equal(401, replacement.response[:status])
        refute_includes(replacement.inspect, "the-secret")
      end

      def test_headers_redacted_leaves_the_headers_of_a_frozen_request_as_they_are
        error = status_error
        error.response[:request].freeze
        error.response.freeze

        replacement = RedactedRequest.headers_redacted(error, [])

        refute_includes(replacement.response[:request][:headers].inspect, "the-secret")
        assert_equal("Basic the-secret", error.response[:request][:headers]["Authorization"])
      end

      def test_request_redacted_replaces_a_parsing_error_whose_message_quotes_the_response
        env = Faraday::Env.from(
          status: 200,
          request_headers: Faraday::Utils::Headers.new("Authorization" => "Basic the-secret"),
          request_body: "refresh_token=the-secret",
          response_body: '{"access_token":the-issued-token}',
        )
        parser_error = JSON::ParserError.new("unexpected token 'the-issued-token}'")
        error = Faraday::ParsingError.new(parser_error, Faraday::Response.new(env))

        replacement = RedactedRequest.request_redacted(error)

        assert_instance_of(Faraday::ParsingError, replacement)
        assert_equal("the response could not be parsed", replacement.message)
        assert_equal(200, replacement.response_status)
        assert_nil(replacement.response_body)
        assert_nil(replacement.wrapped_exception)
        refute_includes(replacement.inspect, "the-secret")
        refute_includes(replacement.inspect, "the-issued-token")
      end

      def test_headers_redacted_keeps_a_parsing_error_and_redacts_its_env
        env = Faraday::Env.from(
          status: 200,
          request_headers: Faraday::Utils::Headers.new("Authorization" => "Bearer the-secret"),
          response_body: "not json",
        )
        error = Faraday::ParsingError.new(JSON::ParserError.new("unexpected token"), Faraday::Response.new(env))

        assert_same(error, RedactedRequest.headers_redacted(error, []))
        assert_equal("[redacted]", error.response.env.request_headers["Authorization"])
      end

      def test_an_error_that_retains_no_request_is_returned_as_it_is
        error = Faraday::ConnectionFailed.new("connection refused")

        assert_same(error, RedactedRequest.request_redacted(error))
      end

      private

      def raised_while_handling(handled)
        begin
          raise handled
        rescue handled.class
          yield
        end
      rescue StandardError => e
        e
      end

      def status_error
        Faraday::ClientError.new(
          "the server responded with status 400 for POST https://user:the-secret@as.example.com/token?key=the-secret",
          {
            status: 400,
            body: '{"error":"invalid_grant"}',
            request: {
              method: :post,
              url: URI("https://user:the-secret@as.example.com/token?key=the-secret"),
              url_path: "/token",
              params: { "key" => "the-secret" },
              headers: Faraday::Utils::Headers.new(
                "Authorization" => "Basic the-secret", "Content-Type" => "application/x-www-form-urlencoded",
              ),
              body: "refresh_token=the-secret",
            },
          },
        )
      end
    end
  end
end
