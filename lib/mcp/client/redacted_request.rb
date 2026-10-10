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

      module_function

      # For the transport: replaces the `Authorization` header alone, where it is. The request is complete by the time
      # the error surfaces, and every request builds its own headers from the connection's defaults, so the rewrite
      # reaches neither those defaults nor a later request.
      def authorization_header_redacted(error)
        return error if redact_authorization_header!(error)

        replacement_for(error, error.message) { response_with_redacted_header(error.response) }
      end

      # For the OAuth flow. The message of the error quotes the URL of the request, or for a parsing error the response body,
      # and a message cannot be modified, so an error that retains a response is always replaced.
      def request_redacted(error)
        return error unless retains_response?(error)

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

      # Whether the header could be redacted where it is. Never raises.
      def redact_authorization_header!(error)
        holder, headers_key = retained_request(error.response)
        redact_header!(holder, headers_key) if holder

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
      # unless a customizer middleware replaced them with a plain Hash or froze them: the name is matched regardless of case
      # so such a Hash is covered too, and a frozen object is swapped for a copy.
      def redact_header!(holder, key)
        headers = holder[key]
        return unless headers.is_a?(Hash)

        names = headers.each_key.select { |name| name.to_s.casecmp?("authorization") }
        return if names.empty?

        headers = holder[key] = headers.dup if headers.frozen?

        names.each do |name|
          headers[name] = REDACTED
        end
      end

      def retains_response?(error)
        pending = [error]
        seen = {}.compare_by_identity
        while (current = pending.shift)
          next if seen.key?(current)

          seen[current] = true
          if current.is_a?(Faraday::Error)
            return true if current.response || current.is_a?(Faraday::ParsingError)

            pending << current.wrapped_exception
          end
          pending << current.cause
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
      def response_with_redacted_header(response)
        return if response.nil?

        response = response.is_a?(Hash) ? response.dup : response_of(env_of(response))
        if response[:request].is_a?(Hash)
          request = response[:request] = response[:request].dup
          request[:headers] = request[:headers].dup if request[:headers].is_a?(Hash)
          redact_header!(request, :headers)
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
        response = response_with_redacted_header(response)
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
