# frozen_string_literal: true

module MCP
  class Client
    # Removes the credentials of a request from the `Faraday::Error` that retains it, before the error leaves the SDK:
    # `Faraday::Error#inspect` prints what is retained, which is what error reporters and log lines do with a `cause`.
    #
    # Both entry points return the error to raise: the one given, or a replacement to raise with `cause: nil`.
    #
    # @api private
    module RedactedRequest
      REDACTED = "[redacted]"
      LOCAL_FAILURES = ["SystemCallError", "SocketError", "EOFError", "Timeout::Error", "OpenSSL::SSL::SSLError"].freeze
      MAX_REASON_LENGTH = 512
      private_constant :REDACTED, :LOCAL_FAILURES, :MAX_REASON_LENGTH

      module_function

      # For the transport: replaces the `Authorization` header and the headers named in `names`, in the error itself where
      # that is possible.
      def headers_redacted(error, names)
        return error if redact_headers_of!(error, names)

        replacement_for(error, error.message) { response_with_redacted_headers(error.response, names) }
      end

      # For the OAuth flow. The message of the error quotes the URL of the request, or for a parsing error the response body,
      # and a message cannot be modified, so an error that retains a response is always replaced.
      def request_redacted(error)
        return error unless retains_response?(error)
        return replacement_for(error, reason_of(error)) { nil } unless retains_response?(error, causes: false)

        status = status_of(error.response)
        message = if error.is_a?(Faraday::ParsingError)
          "the response could not be parsed"
        elsif status
          "the server responded with status #{status}"
        else
          "the request failed"
        end

        replacement_for(error, message) { response_without_credentials(error.response) }
      end

      # Whether the headers could be redacted where they are. Never raises.
      def redact_headers_of!(error, names)
        holder, headers_key = retained_request(error.response)
        redact_headers!(holder, headers_key, names) if holder

        true
      rescue StandardError
        false
      end

      # The object holding the headers of the retained request, with their key.
      def retained_request(response)
        if response.is_a?(Hash)
          request = response[:request]
          return unless request.is_a?(Hash)

          request = response[:request] = request.dup if request.frozen? && !response.frozen?

          [request, :headers]
        elsif (env = env_of(response))
          [env, :request_headers]
        end
      end

      def env_of(response)
        env = response.respond_to?(:env) ? response.env : response

        env if env.respond_to?(:request_headers)
      end

      # The headers are a `Faraday::Utils::Headers`, which spells the name `Authorization` whatever the caller wrote,
      # unless a customizer middleware replaced them with a plain Hash: the name is matched regardless of case so such a Hash is
      # covered too, and a copy is redacted, since the middleware may use the same Hash for the next request.
      def redact_headers!(holder, key, names)
        headers = holder[key]
        return unless headers.is_a?(Hash)

        names = ["authorization", *names]
        matched = headers.each_key.select { |header| names.any? { |name| header.to_s.casecmp?(name) } }
        return if matched.empty?

        headers = holder[key] = headers.dup

        matched.each do |name|
          headers[name] = REDACTED
        end
      end

      def reason_of(error)
        rescued = error.wrapped_exception

        if rescued && rescued.class.ancestors.any? { |ancestor| LOCAL_FAILURES.include?(ancestor.name) }
          rescued.message[0, MAX_REASON_LENGTH]
        else
          "the request failed"
        end
      end

      def retains_response?(error, causes: true)
        pending = [error]
        seen = {}.compare_by_identity
        while (current = pending.shift)
          next if seen.key?(current)

          seen[current] = true
          if current.is_a?(Faraday::Error)
            return true if current.response || current.is_a?(Faraday::ParsingError)

            pending << current.wrapped_exception
          end
          pending << current.cause if causes
          pending.compact!
        end

        false
      end

      # An error class with a constructor of its own may not take these arguments; a `Faraday::Error` then names it.
      def replacement_for(error, message)
        response = begin
          yield
        rescue StandardError
          nil
        end

        begin
          with_backtrace_of(error, error.class.new(message, response))
        rescue StandardError
          with_backtrace_of(error, Faraday::Error.new("#{error.class.name}: #{message}", response))
        end
      end

      def with_backtrace_of(error, replacement)
        replacement.set_backtrace(error.backtrace) if error.backtrace

        replacement
      end

      # A copy of the response, as the Hash that `raise_error` builds.
      def response_with_redacted_headers(response, names)
        return if response.nil?

        response = response.is_a?(Hash) ? response.dup : response_of(env_of(response))
        if response[:request].is_a?(Hash)
          request = response[:request] = response[:request].dup
          request[:headers] = request[:headers].dup if request[:headers].is_a?(Hash)
          redact_headers!(request, :headers, names)
        end

        response
      end

      def response_of(env)
        {
          status: env.status,
          headers: env.response_headers,
          body: env.body,
          request: { method: env.method, url: env.url, headers: env.request_headers, body: env.request_body },
        }
      end

      # Without the body: it may hold what the server issued, or repeat what the request sent.
      def response_without_credentials(response)
        response = response_with_redacted_headers(response, [])
        return unless response

        response.delete(:body)
        response[:request] = request_without_credentials(response[:request]) if response[:request].is_a?(Hash)

        response
      end

      def request_without_credentials(request)
        request = request.dup
        request[:url] = redacted_url(request[:url]) if request[:url]
        request[:params] = REDACTED if request[:params]
        request[:body] = REDACTED unless request[:body].nil?

        request
      end

      def redacted_url(url)
        url = OAuth::Discovery.redact_url(url)
        URI.parse(url)
      rescue URI::Error
        url
      end

      def status_of(response)
        return response[:status] if response.is_a?(Hash)

        env = env_of(response)
        env.status if env.respond_to?(:status)
      end
    end
  end
end
