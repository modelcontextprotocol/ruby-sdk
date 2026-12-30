# frozen_string_literal: true

require "time"

module MCP
  # The Events extension (SEP-3415, `io.modelcontextprotocol/events`): a client subscribes to typed events of
  # an upstream system and resumes from a cursor. The SDK serves the poll delivery mode (`events/list` and
  # `events/poll`); the push and webhook modes are not implemented.
  #
  # Experimental: the extension is at the Beta stage, and this API may change in a minor release.
  #
  # https://github.com/modelcontextprotocol/ext-events
  module Events
    EXTENSION_ID = "io.modelcontextprotocol/events"

    # What `events/poll` suggests as `nextPollMs` for an event type that names no interval of its own.
    DEFAULT_NEXT_POLL_MS = 5_000

    # The most events one `events/poll` returns for an event type that names no limit of its own; a request asking
    # for more is answered with this many.
    DEFAULT_MAX_EVENTS = 100

    # A `maxAgeMs` above this (about 31,700 years) is taken as no bound: it is a client's number, of any size,
    # and the server computes a time from it.
    #
    # @api private
    MAX_AGE_MS_CEILING = 10**15

    # The error codes of the extension. The specification allocates them after the codes of the core protocol and
    # notes that the allocation may still move, so they are kept in this one place.
    module ErrorCodes
      NOT_FOUND = -32023
      FORBIDDEN = -32024
      RESOURCE_EXHAUSTED = -32025
      UNSUPPORTED = -32026
      CALLBACK_ENDPOINT_ERROR = -32027
    end

    # Raised by an event type to refuse a subscription with one of the extension's errors, e.g.
    # `raise MCP::Events::Error.forbidden("Not a member of this project")`. The message and `data` reach the client.
    class Error < StandardError
      attr_reader :code, :data

      def initialize(message, code:, data: nil)
        super(message)
        @code = code
        @data = data
      end

      class << self
        def forbidden(message = "Forbidden", data: nil)
          new(message, code: ErrorCodes::FORBIDDEN, data: data)
        end

        # `limit` names the limit that was reached (e.g. "subscriptions"), and `max` its value when that helps.
        def resource_exhausted(message = "Resource exhausted", limit:, max: nil)
          new(message, code: ErrorCodes::RESOURCE_EXHAUSTED, data: { limit: limit, max: max }.compact)
        end

        # `feature` names what is not supported (e.g. "deliveryMode"), with the `value` that was asked for or
        # the `reason` it is refused.
        def unsupported(message = "Unsupported", feature:, value: nil, reason: nil)
          new(message, code: ErrorCodes::UNSUPPORTED, data: { feature: feature, value: value, reason: reason }.compact)
        end
      end
    end

    # One event, as an event type's `check` returns it. `event_id` is the upstream system's stable identifier of
    # the event, which a client deduplicates on; `data` is the payload the event type's `payload_schema` describes.
    # The server adds the event type's name.
    class Occurrence
      attr_reader :event_id, :data, :timestamp, :time, :meta

      # `timestamp` is when the event happened: a Time, or a String in ISO 8601, which is sent as given.
      def initialize(event_id:, data:, timestamp: Time.now, meta: nil)
        raise ArgumentError, "event_id must be a non-empty String (got #{event_id.inspect})." unless event_id.is_a?(String) && !event_id.empty?
        raise ArgumentError, "data must be a Hash (got #{data.class})." unless data.is_a?(Hash)

        @time = case timestamp
        when Time
          timestamp
        when String
          begin
            Time.iso8601(timestamp)
          rescue ArgumentError
            raise ArgumentError, "timestamp must be in ISO 8601 (got #{timestamp.inspect})."
          end
        else
          raise ArgumentError, "timestamp must be a Time or a String (got #{timestamp.class})."
        end
        @event_id = event_id
        @data = data
        @timestamp = timestamp
        @meta = meta
      end

      def to_h(name)
        {
          eventId: event_id,
          name: name,
          # `getutc`, since `utc` would convert the caller's Time in place and raises on a frozen one.
          timestamp: timestamp.is_a?(Time) ? timestamp.getutc.iso8601(3) : timestamp,
          data: data,
          _meta: meta,
        }.compact
      end
    end

    # What an event type's `check` returns: the events after the cursor it was given, and the cursor to resume from.
    #
    # `cursor` is opaque to the SDK and to the client; `nil` says that the event type keeps no history to resume in.
    # `truncated` says that delivery starts later than the cursor that was asked for, so events may have been skipped.
    # `has_more` says that more events are already waiting, so the client polls again at once.
    class Batch
      attr_reader :events, :cursor, :truncated, :has_more, :next_poll_ms

      def initialize(cursor:, events: [], truncated: false, has_more: false, next_poll_ms: nil)
        unless events.is_a?(Array) && events.all? { |event| event.is_a?(Occurrence) }
          raise ArgumentError, "events must be an Array of MCP::Events::Occurrence."
        end
        raise ArgumentError, "cursor must be a String or nil (got #{cursor.class})." unless cursor.nil? || cursor.is_a?(String)
        unless next_poll_ms.nil? || (next_poll_ms.is_a?(Integer) && next_poll_ms >= 0)
          raise ArgumentError, "next_poll_ms must be a non-negative Integer or nil (got #{next_poll_ms.inspect})."
        end
        # Anything else that is truthy, the String "false" for one, would be sent as true.
        { truncated: truncated, has_more: has_more }.each do |flag, value|
          raise ArgumentError, "#{flag} must be true, false or nil (got #{value.inspect})." unless [true, false, nil].include?(value)
        end

        @events = events
        @cursor = cursor
        @truncated = truncated ? true : false
        @has_more = has_more ? true : false
        @next_poll_ms = next_poll_ms
      end
    end

    class << self
      # The capability a server that serves events advertises under `capabilities.extensions`.
      def capability
        { EXTENSION_ID => {} }
      end
    end
  end
end
