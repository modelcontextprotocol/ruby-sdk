# frozen_string_literal: true

require "digest"
require_relative "../error_codes"

module MCP
  class Client
    # One page of `events/list`: `events` is a frozen Array of the event type descriptors as the server sent them
    # (Hashes with String keys: `name`, `title`, `description`, `delivery`, `inputSchema`, `payloadSchema`).
    ListEventsResult = Struct.new(:events, :next_cursor, :meta, keyword_init: true) do
      def initialize(**kwargs)
        super(**kwargs)
        freeze
      end
    end

    # The answer to one `events/poll`: `events` is a frozen Array of occurrences as the server sent them (Hashes
    # with String keys: `eventId`, `name`, `timestamp`, `data`), `cursor` the position to poll from next (nil
    # when the event type keeps no history), `truncated` whether events may have been skipped before this batch,
    # `has_more` whether more are already waiting, and `next_poll_ms` the interval the server asks for.
    PollEventsResult = Struct.new(:events, :cursor, :truncated, :has_more, :next_poll_ms, :meta, keyword_init: true) do
      def initialize(**kwargs)
        super(**kwargs)
        freeze
      end
    end

    # Raised before anything is sent when the server has not advertised the Events extension: the extension
    # forbids sending its requests to such a server.
    class EventsNotAdvertisedError < StandardError; end

    # Raised when a server answers `events/list` or `events/poll` with something that is not a result of that method.
    class EventsResultError < StandardError; end

    # Client side of the Events extension (SEP-3415), poll delivery, mixed into `MCP::Client`: `list_events`,
    # `poll_events`, `watch_events` and `events_capability`.
    #
    # Experimental, as the extension is: this API may change in a minor release.
    #
    # Event payloads come from systems the server does not control; treat them as untrusted input, as tool results are.
    module Events
      # The shortest wait between two polls of `watch_events`, whatever interval the server asks for.
      DEFAULT_POLL_INTERVAL_FLOOR = 1.0

      # The longest wait between two polls of `watch_events`, whatever interval the server asks for.
      DEFAULT_MAX_POLL_INTERVAL = 3_600.0

      # The waits of `watch_events` after a poll that failed for a reason waiting may cure: the first is drawn from
      # this range, and each further one in a row doubles, up to the ceiling.
      WATCH_RETRY_DELAY = (1.0..5.0).freeze
      MAX_WATCH_RETRY_DELAY = 60.0

      # A request that failed in one of these ways fails the same way the next time.
      REQUEST_REFUSALS = [:bad_request, :unauthorized, :forbidden, :not_found, :unprocessable_entity, :unsupported_media_type].freeze
      private_constant :REQUEST_REFUSALS

      # How many polls `watch_events` sends in a row without waiting while the server reports more events waiting.
      MAX_IMMEDIATE_POLLS = 100

      # How many event ids `watch_events` remembers, to drop an event it already yielded.
      DEDUP_MEMORY_SIZE = 1_000

      # The Events settings the server advertised, or nil when it did not advertise the extension (or the client is
      # not connected), in which case every call below raises `EventsNotAdvertisedError`.
      def events_capability
        return unless transport.respond_to?(:modern?) && transport.modern?

        extensions = server_capabilities
        extensions = extensions["extensions"] if extensions.is_a?(Hash)
        settings = extensions[MCP::Events::EXTENSION_ID] if extensions.is_a?(Hash)

        settings.is_a?(Hash) ? settings : nil
      end

      # Fetches one page of the event types the server offers. An event type whose `x-mcp-header` annotations are
      # invalid is left out, as a tool is.
      def list_events(cursor: nil, meta: nil, cancellation: nil)
        ensure_events_advertised!

        params = cursor ? { cursor: cursor } : nil
        response = request(method: Methods::EVENTS_LIST, params: params, meta: meta, cancellation: cancellation)
        raise EventsResultError, "events/list returned no response object." unless response.is_a?(Hash)

        result = response["result"]
        events = result["events"] if result.is_a?(Hash)
        raise EventsResultError, "events/list returned no `events` Array." unless events.is_a?(Array)

        next_cursor = result["nextCursor"]
        raise EventsResultError, "events/list returned a `nextCursor` that is not a String of valid UTF-8." unless next_cursor.nil? || events_text?(next_cursor)

        listed = events.select { |event| event.is_a?(Hash) && !exclude_invalid_event_x_mcp_header?(event) }

        ListEventsResult.new(events: listed.freeze, next_cursor: next_cursor, meta: result["_meta"])
      end

      # Reads one subscription once: the events after `cursor` for the event type `name` with these `arguments`.
      # A nil `cursor` asks for "from now": the result holds no events, only the cursor to poll from next
      # (an event type that keeps no history answers with the events it still holds and a nil cursor).
      #
      # `max_age_ms` bounds how far back a stale cursor may replay, and `max_events` how many events come back.
      # A server that refuses the request for its routing headers is asked for its event types again and the poll
      # sent once more, since the refusal means that the client's knowledge of the event type is out of date.
      def poll_events(name:, arguments: nil, cursor: nil, max_age_ms: nil, max_events: nil, meta: nil, cancellation: nil)
        ensure_events_advertised!
        raise ArgumentError, "The value of name must be a String (got #{name.class})." unless name.is_a?(String)
        raise ArgumentError, "The value of cursor must be a String or nil (got #{cursor.class})." unless cursor.nil? || cursor.is_a?(String)

        params = { name: name, arguments: arguments || {}, cursor: cursor }
        params[:maxAgeMs] = max_age_ms if max_age_ms
        params[:maxEvents] = max_events if max_events

        refreshed = false
        response = begin
          request(method: Methods::EVENTS_POLL, params: params, meta: meta, cancellation: cancellation)
        rescue ServerError, RequestHandlerError => e
          raise if refreshed || !events_header_mismatch?(e)

          refreshed = true
          fetch_all_pages { |page_cursor| list_events(cursor: page_cursor, cancellation: cancellation) }
          retry
        end
        raise EventsResultError, "events/poll returned no response object." unless response.is_a?(Hash)

        result = response["result"]
        events = result["events"] if result.is_a?(Hash)
        unless events.is_a?(Array) && events.all? { |event| event.is_a?(Hash) && events_text?(event["eventId"]) }
          raise EventsResultError, "events/poll returned no `events` Array of objects with an `eventId` of valid UTF-8."
        end
        next_cursor = result["cursor"]
        raise EventsResultError, "events/poll returned a cursor that is not a String of valid UTF-8." unless next_cursor.nil? || events_text?(next_cursor)

        PollEventsResult.new(
          events: events.freeze,
          cursor: next_cursor,
          truncated: result["truncated"] == true,
          has_more: result["hasMore"] == true,
          next_poll_ms: result["nextPollMs"],
          meta: result["_meta"],
        )
      end

      # Polls one subscription until the block breaks out or `cancellation` is cancelled, and yields each batch that
      # holds events, moves the cursor or reports a gap, as a `PollEventsResult` without the events this call already
      # yielded.
      #
      #   client.watch_events(name: "incident.created", arguments: { service: "api" }, cursor: saved_cursor) do |batch|
      #     reload_everything if batch.truncated
      #     batch.events.each { |event| handle(event) }
      #     save(batch.cursor) if batch.cursor
      #   end
      #
      # The cursor is the application's to keep: persist `batch.cursor` once the batch is handled, and pass it as
      # `cursor:` to resume after a restart. A nil cursor is never a position to resume from. Between polls it waits
      # for the interval the server asks for, never less than `poll_interval_floor` nor more than `max_poll_interval`
      # seconds, and a cancellation ends the wait. `max_age_ms` is sent until the backlog that the first poll found is read.
      #
      # While the server says that more events are waiting it polls again at once, as long as the poll brought
      # something (an event it had not yielded, or another cursor) and for at most `MAX_IMMEDIATE_POLLS` polls in a row.
      # Past either, it waits for the floor first, so a server that keeps saying "more" is not polled in a tight loop.
      def watch_events(
        name:,
        arguments: nil,
        cursor: nil,
        max_age_ms: nil,
        max_events: nil,
        poll_interval_floor: DEFAULT_POLL_INTERVAL_FLOOR,
        max_poll_interval: DEFAULT_MAX_POLL_INTERVAL,
        cancellation: nil
      )
        raise ArgumentError, "watch_events needs a block." unless block_given?
        # The floor is what keeps a server that always reports more events from being polled without a pause.
        unless poll_interval_floor.is_a?(Numeric) && poll_interval_floor.finite? && poll_interval_floor > 0
          raise ArgumentError, "The value of poll_interval_floor must be a positive number."
        end
        unless max_poll_interval.is_a?(Numeric) && max_poll_interval.finite? && max_poll_interval >= poll_interval_floor
          raise ArgumentError, "The value of max_poll_interval must be a number not below poll_interval_floor."
        end

        seen = {}
        immediate_polls = 0
        until cancellation&.cancelled?
          batch = poll_events_for_watch(name: name, arguments: arguments, cursor: cursor, max_age_ms: max_age_ms, max_events: max_events, cancellation: cancellation)
          break if batch.nil?

          # The bound holds for the whole backlog the first poll found, which may take several polls to read.
          max_age_ms = nil unless batch.has_more
          progressed = batch.cursor != cursor
          cursor = batch.cursor

          fresh = batch.events.reject { |event| already_seen_event?(seen, event["eventId"]) }
          progressed ||= !fresh.empty?
          # A batch without events still moves the cursor the application keeps, so it is yielded when it does.
          if progressed || batch.truncated
            yield PollEventsResult.new(**batch.to_h.merge(events: fresh.freeze))
          end

          if batch.has_more
            immediate_polls += 1
            next if progressed && immediate_polls < MAX_IMMEDIATE_POLLS

            interval = poll_interval_floor
          else
            interval = batch.next_poll_ms.is_a?(Numeric) && batch.next_poll_ms.finite? ? batch.next_poll_ms / 1000.0 : 0
            interval = [[interval, poll_interval_floor].max, max_poll_interval].min
          end

          immediate_polls = 0
          wait_for_next_events_poll(interval, cancellation)
        end
      rescue CancelledError
        # The watch's own cancellation ends it the same way whether it falls between two requests or on one.
        raise unless cancellation&.cancelled?
      end

      private

      def events_text?(value)
        value.is_a?(String) && value.valid_encoding?
      end

      def ensure_events_advertised!
        return if events_capability

        if connected?
          raise EventsNotAdvertisedError, "The server has not advertised #{MCP::Events::EXTENSION_ID}; connect on the 2026-07-28 lifecycle to a server that serves events."
        else
          raise EventsNotAdvertisedError, "The client is not connected; connect on the 2026-07-28 lifecycle to a server that serves events."
        end
      end

      # Whether a failed request was refused as a header mismatch (`-32020`). A transport hands that code over in
      # a `ServerError`; the HTTP transport, for which the refusal is an HTTP 400, raises a `RequestHandlerError`
      # that carries the response, whose body is the JSON-RPC error.
      def events_header_mismatch?(error)
        return error.code == MCP::ErrorCodes::HEADER_MISMATCH if error.is_a?(ServerError)
        return false unless error.error_type == :bad_request && error.original_error.respond_to?(:response)

        response = error.original_error.response
        body = response[:body] if response.is_a?(Hash)
        body = JSON.parse(body) if body.is_a?(String)

        body.is_a?(Hash) && body["error"].is_a?(Hash) && body["error"]["code"] == MCP::ErrorCodes::HEADER_MISMATCH
      rescue JSON::ParserError
        false
      end

      # Remembers an event id and says whether it was known. The memory is bounded: the oldest id goes first, so
      # a long watch does not grow, at the cost of no longer recognizing a duplicate that is that old. An id is kept
      # as its digest, so its length, which is the server's to choose, does not decide how much is kept.
      def already_seen_event?(seen, event_id)
        return false unless event_id.is_a?(String)

        digest = Digest::SHA256.digest(event_id)
        return true if seen.key?(digest)

        seen[digest] = true
        seen.delete(seen.first.first) if seen.size > DEDUP_MEMORY_SIZE
        false
      end

      def wait_for_next_events_poll(seconds, cancellation)
        return unless seconds > 0
        return sleep(seconds) unless cancellation

        mutex = Mutex.new
        woken = ConditionVariable.new
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        hook = cancellation.on_cancel { |_reason| mutex.synchronize { woken.signal } }

        # The hook signals under the mutex, so a cancellation cannot fall between the check and the wait. A condition
        # variable may wake early, so the wait is repeated until the time is up.
        mutex.synchronize do
          until cancellation.cancelled?
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            break unless remaining > 0

            woken.wait(mutex, remaining)
          end
        end
      ensure
        cancellation&.off_cancel(hook)
      end

      def exclude_invalid_event_x_mcp_header?(event)
        return false unless transport.respond_to?(:modern?) && transport.modern?

        scan = McpParamHeaders.scan(event["inputSchema"])
        return false if scan[:valid]

        name = event["name"]

        # Both pieces are the server's: `dump` keeps control characters and bidirectional overrides out of the log line.
        warn("MCP::Client: excluding event type #{(name.is_a?(String) ? name : name.inspect).dump} from events/list: #{scan[:reason].dump}")
        true
      end

      # One poll of `watch_events`, with what a subscription recovers from. A failure of the connection, an answer
      # that names no reason, or an internal error of the server is waited out, each time longer. An event type that
      # the server does not know, or whose schema it says has changed, is looked for in the list again, and polled
      # once more while it is still offered. Everything else is raised. nil once the cancellation is cancelled.
      def poll_events_for_watch(cancellation:, **subscription)
        relisted = false
        # The refusal that the list is to confirm or clear. It is kept across the waits, so that a list that fails
        # is asked for again and not taken for an answer.
        changed = nil
        delay = nil

        loop do
          if changed
            pages = fetch_all_pages { |page_cursor| list_events(cursor: page_cursor, cancellation: cancellation) }
            raise changed unless pages.flat_map(&:events).any? { |event| event["name"] == subscription[:name] }

            changed = nil
          end

          return poll_events(cancellation: cancellation, **subscription)
        rescue ServerError, RequestHandlerError => e
          if e.is_a?(ServerError) && !relisted && events_type_changed?(e)
            relisted = true
            changed = e
            next
          end
          raise unless events_request_lost?(e)
          return if cancellation&.cancelled?
          raise if events_capability.nil?
          raise if transport.respond_to?(:server_output_ended?) && transport.server_output_ended?
          raise if transport.respond_to?(:server_input_ended?) && transport.server_input_ended?

          delay = delay ? [delay * 2, MAX_WATCH_RETRY_DELAY].min : rand(WATCH_RETRY_DELAY)
          wait_for_next_events_poll(delay, cancellation)
          return if cancellation&.cancelled?
        end
      end

      def events_type_changed?(error)
        data = error.data.is_a?(Hash) ? error.data : {}

        # `kind` may say what was not found; a poll names nothing but its event type.
        (error.code == MCP::Events::ErrorCodes::NOT_FOUND && [nil, "event"].include?(data["kind"])) ||
          (error.code == MCP::Events::ErrorCodes::UNSUPPORTED && data["reason"] == "schema_changed")
      end

      # Whether a failed request is worth sending again: not a refusal, not a request that cannot be written, and
      # not an answer over the limit on a message's size, which would come again for the same cursor.
      def events_request_lost?(error)
        # An internal error says nothing against the request, which the server may answer the next time.
        return error.code == JsonRpcHandler::ErrorCode::INTERNAL_ERROR if error.is_a?(ServerError)

        original = error.original_error
        return false if REQUEST_REFUSALS.include?(error.error_type) || original.is_a?(JSON::GeneratorError)

        # The HTTP transport keeps its error class to itself, so it is told by its name.
        !original.class.name.to_s.end_with?("::MessageTooLargeError")
      end
    end
  end
end
