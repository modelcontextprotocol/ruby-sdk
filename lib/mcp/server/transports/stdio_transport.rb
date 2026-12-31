# frozen_string_literal: true

require "json"
require_relative "../../transport"

module MCP
  class Server
    module Transports
      class StdioTransport < Transport
        STATUS_INTERRUPTED = Signal.list["INT"] + 128

        # Default upper bound on a single newline-delimited frame. CRuby's `IO#gets`
        # without a limit accumulates bytes until a newline arrives, so a peer that
        # never emits one can grow a single String until the process is OOM-killed.
        # 4 MiB is large enough for any realistic JSON-RPC frame, including
        # base64-embedded images.
        MAX_LINE_BYTES = 4 * 1024 * 1024

        def initialize(server, max_line_bytes: MAX_LINE_BYTES)
          super(server)
          @open = false
          @session = nil
          # Reject `nil` or non-positive values: `IO#gets("\n", nil)` and a negative
          # limit read without an upper bound, which would silently disable the
          # protection this option exists to provide.
          unless max_line_bytes.is_a?(Integer) && max_line_bytes > 0
            raise ArgumentError, "max_line_bytes must be a positive Integer"
          end

          @max_line_bytes = max_line_bytes
          # The client's reply to each request `send_request` waits for, by request id; `nil` until it arrives.
          @client_replies = {}
          @write_mutex = Mutex.new
          $stdin.set_encoding("UTF-8")
          $stdout.set_encoding("UTF-8")
        end

        def open
          @open = true
          @session = ServerSession.new(server: @server, transport: self)
          while @open
            begin
              line = read_line($stdin)
            rescue RequestHandlerError => e
              # Stop accumulating and end the connection gracefully rather than
              # letting an unbounded read exhaust memory or escape as an uncaught
              # backtrace. Scoped to the read so genuine request errors raised while
              # handling a frame are not swallowed here.
              @open = false
              @server.configuration.exception_reporter.call(e, { error: "stdio frame exceeds limit" })
              break
            end
            break if line.nil? || !@open

            line = strip_frame(line)

            # Reset for each frame: the loop body shares one scope, so a frame whose parse raises would otherwise
            # be answered with the previous frame's id.
            parsed = nil

            begin
              parsed = parse_line(line)
              response = parsed ? dispatch_with_era(parsed) : @session.handle_json(line)

              send_response(response) if response
            rescue StandardError => e
              # One frame must not end the connection: a reply that cannot be generated (a request string
              # the JSON parser passed through without being valid UTF-8, echoed by the SDK or a handler) or
              # any other failure past the server's own error handling answers that frame with Internal error,
              # unless the frame is a notification, which gets no response.
              @server.configuration.exception_reporter.call(e, { error: "Failed to handle stdio frame" })

              send_response(internal_error_response(parsed)) unless parsed.is_a?(Hash) && !parsed.key?(:id)
            end
          end
        rescue Interrupt
          warn("\nExiting...")

          exit(STATUS_INTERRUPTED)
        end

        def close
          @open = false
        end

        def send_response(message)
          json_message = message.is_a?(String) ? message : JSON.generate(message)
          @write_mutex.synchronize do
            $stdout.puts(json_message)
            $stdout.flush
          end
        end

        # The error answering a frame whose handling failed. It carries the request id when the frame was
        # a single request whose id can be written back, and no `id` otherwise, as for an id that could not be read.
        def internal_error_response(parsed)
          response = { jsonrpc: JsonRpcHandler::Version::V2_0 }
          id = parsed[:id] if parsed.is_a?(Hash)
          response[:id] = id if !id.nil? && JsonRpcHandler.valid_id?(id)
          response[:error] = { code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR, message: "Internal error" }
          response
        end

        SUBSCRIPTION_NOTIFICATIONS = [
          Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED,
          Methods::NOTIFICATIONS_PROMPTS_LIST_CHANGED,
          Methods::NOTIFICATIONS_RESOURCES_LIST_CHANGED,
          Methods::NOTIFICATIONS_RESOURCES_UPDATED,
        ].freeze
        private_constant :SUBSCRIPTION_NOTIFICATIONS

        # Sessions a server-wide log broadcast is offered to, each applying its own level or the server default.
        # Public only so that `Server#notify_log_message` can call it. Custom transports may implement this hook;
        # returning `nil` keeps the server-wide filter.
        #
        # @api private
        # @return [Array<ServerSession>, nil]
        def logging_sessions
          return unless @session

          @session.era == :legacy ? [@session] : []
        end

        def send_notification(method, params = nil)
          # In the modern lifecycle these reach a client only over a `subscriptions/listen` stream it opened,
          # which this transport does not serve, so there is no one to send them to.
          return false if @session&.era == :modern && SUBSCRIPTION_NOTIFICATIONS.include?(method.to_s)

          notification = {
            jsonrpc: "2.0",
            method: method,
          }
          notification[:params] = params if params

          send_response(notification)
          true
        rescue => e
          @server.configuration.exception_reporter.call(e, { error: "Failed to send notification" })
          false
        end

        # NOTE: This signature deliberately matches the abstract `Transport#send_request` contract
        # (`method, params = nil`) without the cancellation kwargs that `StreamableHTTPTransport#send_request` accepts.
        # On Ruby 2.7 the project's supported minimum a method that mixes a positional `params` Hash with
        # explicit keyword arguments cannot be called as `send_request(method, { ... })` - the trailing Hash would be
        # auto-promoted to keyword arguments. Stdio is single-threaded and blocks on `$stdin.gets`, so nested-request
        # cancellation has very limited value here regardless; servers that need cancellation propagation for nested
        # server-to-client requests should use `StreamableHTTPTransport`.
        def send_request(method, params = nil)
          # The modern lifecycle (SEP-2575) forbids server-initiated JSON-RPC requests;
          # multi round-trip `input_required` results (SEP-2322) replace them.
          if @session && @session.era == :modern
            raise "Server-initiated requests are not available in the modern lifecycle (SEP-2575)."
          end

          request_id = generate_request_id
          request = { jsonrpc: "2.0", id: request_id, method: method }
          request[:params] = params if params

          begin
            send_response(request)
          rescue => e
            @server.configuration.exception_reporter.call(e, { error: "Failed to send request" })
            raise
          end

          @client_replies[request_id] = nil

          # A frame handled below can make a request of its own, and that nested wait reads the frames meanwhile.
          # The client may answer the two in any order, so each wait keeps the replies it reads for the others.
          until (reply = @client_replies[request_id])
            line = @open ? read_line($stdin) : nil
            raise "Transport closed while waiting for response to #{method} request." unless line

            begin
              parsed = JSON.parse(strip_frame(line), symbolize_names: true)
            rescue JSON::ParserError, EncodingError => e
              @server.configuration.exception_reporter.call(e, { error: "Failed to parse response" })
              raise
            end

            # A frame that is not an object is not a reply; it is answered like any other frame, as `open` does.
            if parsed.is_a?(Hash) && !parsed.key?(:method) && @client_replies.key?(parsed[:id])
              @client_replies[parsed[:id]] = parsed
            elsif !@open
              raise "Transport closed while waiting for response to #{method} request."
            else
              response = @session ? dispatch_with_era(parsed) : @server.handle(parsed)
              send_response(response) if response
            end
          end

          if reply.key?(:error)
            error = reply[:error].is_a?(Hash) ? reply[:error] : {}
            raise StandardError, "Client returned an error for #{method} request (code: #{error[:code]}): #{error[:message]}"
          end

          reply[:result]
        ensure
          @client_replies.delete(request_id)
        end

        private

        # Reads one newline-delimited frame, bounded by `@max_line_bytes`. Returns
        # the line (including its trailing newline) or `nil` at EOF. Raises when the
        # limit is reached before a newline arrives, which signals a peer streaming
        # an unbounded frame. A short final frame without a trailing newline (EOF) is
        # still returned, since its length stays under the limit.
        def read_line(io)
          line = io.gets("\n", @max_line_bytes)
          if line && !line.end_with?("\n") && line.bytesize >= @max_line_bytes
            raise RequestHandlerError.new(
              "stdio frame exceeds #{@max_line_bytes} bytes without a newline",
              nil,
              error_type: :internal_error,
            )
          end

          line
        end

        # Strips a frame as bytes. `$stdin` is read as UTF-8, and `String#strip` raises for a UTF-8 string holding
        # an invalid byte at either end on every supported Ruby, and anywhere in it from Ruby 3.2 on, so one such
        # frame would end the read loop instead of being answered. As bytes, it reaches the parser, which refuses
        # what is not JSON with a parse error.
        def strip_frame(line)
          line.b.strip.force_encoding(Encoding::UTF_8)
        end

        # Parses a frame once so era classification can inspect its method and `_meta`.
        # Returns `nil` for frames that are neither a JSON object nor a batch to serve; those fall back to
        # `ServerSession#handle_json` so protocol-level error responses stay identical.
        def parse_line(line)
          parsed = JSON.parse(line, symbolize_names: true)
          parsed if parsed.is_a?(Hash) || batch?(parsed)
        rescue JSON::ParserError, EncodingError
          # `symbolize_names` raises `EncodingError` for a key that is not valid UTF-8; `handle_json` answers the parse error.
          nil
        end

        # An empty batch and one over the limit are refused as a whole, which is left to `JsonRpcHandler`.
        def batch?(parsed)
          parsed.is_a?(Array) && !parsed.empty? && parsed.size <= JsonRpcHandler::MAX_BATCH_LENGTH
        end

        # Serves one frame under the dual-era model (SEP-2575): the first era-distinctive message to succeed locks
        # the connection era. A successful `initialize` locks `:legacy` inside `Server#init`; a successful `server/discover`
        # or a successful request carrying the full modern `_meta` triple locks `:modern`. Era-violating frames
        # (an `initialize` after a modern lock, a modern envelope after a legacy lock, or a missing envelope after a modern lock)
        # are rejected in-band by `Server#lift_request_envelope`.
        def dispatch_with_era(parsed)
          return dispatch_batch_with_era(parsed) if batch?(parsed)

          # Passing `auth_info:` keeps Ruby 2.7 from taking the request Hash as keyword arguments,
          # which works but warns that the conversion is deprecated.
          response = @session.handle(parsed, auth_info: nil)
          lock_modern_era_on_success(parsed, response)
          response
        end

        # The messages of a batch are served one at a time, so each one meets the era that the one before it locked,
        # as the frames of a connection do. A message that is not an object goes as a batch of its own,
        # for the error that a batch answers it with.
        def dispatch_batch_with_era(batch)
          responses = batch.each_with_object([]) do |message, served|
            response = message.is_a?(Hash) ? dispatch_with_era(message) : @session.handle([message], auth_info: nil)
            served << response if response
            break served unless @open
          end
          return if responses.empty?

          response = responses.one? ? responses.first : responses
          begin
            JSON.generate(response)
          rescue JSON::GeneratorError => e
            @server.configuration.exception_reporter.call(e, { error: "Failed to generate response" })
            JSON.generate(JsonRpcHandler.encodable_response(response))
          end
        end

        def lock_modern_era_on_success(parsed, response)
          return if @session.era
          return if !response.is_a?(Hash) || response.key?(:error)
          return if parsed[:method] != Methods::SERVER_DISCOVER && !RequestEnvelope.modern?(parsed[:params])

          @session.lock_era!(:modern)
        end
      end
    end
  end
end
