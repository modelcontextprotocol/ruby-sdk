# frozen_string_literal: true

require_relative "core_ext/abstract_method_error"

module MCP
  # An event type of the Events extension (SEP-3415): what a client finds in `events/list` and names in `events/poll`.
  # Defined as a subclass, with `MCP::EventType.define`, or with `MCP::Server#define_event`.
  #
  #   class IncidentCreated < MCP::EventType
  #     event_name "incident.created"
  #     title "Incident created"
  #     description "A new incident was opened"
  #     input_schema(properties: { service: { type: "string" } }, required: ["service"])
  #     payload_schema(properties: { id: { type: "string" }, severity: { type: "string" } })
  #
  #     def self.authorize(arguments, server_context:)
  #       subject = server_context.auth_info&.subject
  #       !subject.nil? && Team.member?(subject, arguments[:service])
  #     end
  #
  #     def self.check(arguments, cursor, max_events:, server_context:)
  #       page = Incidents.after(cursor, service: arguments[:service], limit: max_events)
  #       events = page.items.map { |item| MCP::Events::Occurrence.new(event_id: item.id, data: item.to_h, timestamp: item.created_at) }
  #       MCP::Events::Batch.new(events: events, cursor: page.cursor, has_more: page.more?)
  #     end
  #   end
  #
  # Experimental, as the extension is: this API may change in a minor release.
  class EventType
    DELIVERY_POLL = "poll"

    class << self
      NOT_SET = Object.new

      attr_reader :title_value, :description_value, :next_poll_ms_value, :max_events_value, :meta_value

      # Returns the events after `cursor` for a subscription with these `arguments`, as an `MCP::Events::Batch`.
      #
      # `cursor` is the one a previous batch returned, or `nil` for "from now": then the batch holds no events, only
      # the cursor to resume from. A cursor the upstream can no longer serve from is answered from the oldest position
      # it has, with `truncated: true`. `max_age_ms`, when given, moves the start to the later of the cursor and that
      # long ago. At most `max_events` events are returned, with `has_more: true` when more are waiting.
      #
      # An event type whose upstream has no position to resume from returns `cursor: nil` in every batch, with
      # the events it still holds: a client then polls with a nil cursor every time and drops what it has seen.
      #
      # An implementation takes `arguments`, `cursor` and `max_events:`, which it has to hold to; `max_age_ms:` and
      # `server_context:` are passed when it declares them. It may raise `MCP::Events::Error` to refuse.
      def check(arguments, cursor, max_age_ms: nil, max_events: nil, server_context: nil)
        raise AbstractMethodError, "#{name_value || self} must implement check"
      end

      # Whether this caller may subscribe with these `arguments`; asked on every `events/poll`, before `check`.
      # There is no default: an event type for every caller is one that says so, and not one that left this out.
      # `server_context.auth_info` holds the verified access token, when there is one.
      def authorize(arguments, server_context: nil)
        raise AbstractMethodError, "#{name_value || self} must implement authorize"
      end

      def to_h
        {
          name: name_value,
          title: title_value,
          description: description_value,
          delivery: [DELIVERY_POLL],
          inputSchema: input_schema_value.to_h,
          payloadSchema: payload_schema_value.to_h,
          _meta: meta_value,
        }.compact
      end

      def inherited(subclass)
        super
        subclass.instance_variable_set(:@name_value, nil)
        subclass.instance_variable_set(:@title_value, nil)
        subclass.instance_variable_set(:@description_value, nil)
        subclass.instance_variable_set(:@input_schema_value, nil)
        subclass.instance_variable_set(:@payload_schema_value, nil)
        subclass.instance_variable_set(:@next_poll_ms_value, nil)
        subclass.instance_variable_set(:@max_events_value, nil)
        subclass.instance_variable_set(:@meta_value, nil)
      end

      def event_name(value = NOT_SET)
        if value == NOT_SET
          name_value
        else
          @name_value = value
        end
      end

      def name_value
        @name_value || (name.nil? ? nil : StringUtils.handle_from_class_name(name))
      end

      def title(value = NOT_SET)
        if value == NOT_SET
          @title_value
        else
          @title_value = value
        end
      end

      def description(value = NOT_SET)
        if value == NOT_SET
          @description_value
        else
          @description_value = value
        end
      end

      # The JSON Schema of a subscription's `arguments`. A property may carry `x-mcp-header`, as a tool's may.
      def input_schema(value = NOT_SET)
        if value == NOT_SET
          input_schema_value
        else
          @input_schema_value = value.is_a?(Tool::InputSchema) ? value : Tool::InputSchema.new(value)
        end
      end

      def input_schema_value
        @input_schema_value || Tool::InputSchema.new
      end

      # The JSON Schema of an event's `data`.
      def payload_schema(value = NOT_SET)
        if value == NOT_SET
          payload_schema_value
        else
          @payload_schema_value = value.is_a?(Tool::Schema) ? value : Tool::Schema.new(value)
        end
      end

      def payload_schema_value
        @payload_schema_value || Tool::Schema.new
      end

      # Milliseconds the client is asked to wait before its next poll, for a batch that names none.
      def next_poll_ms(value = NOT_SET)
        if value == NOT_SET
          @next_poll_ms_value
        else
          unless value.nil? || (value.is_a?(Integer) && value >= 0)
            raise ArgumentError, "next_poll_ms must be a non-negative Integer or nil (got #{value.inspect})."
          end

          @next_poll_ms_value = value
        end
      end

      # The most events one poll returns; a request asking for more is answered with this many.
      def max_events(value = NOT_SET)
        if value == NOT_SET
          @max_events_value
        else
          unless value.nil? || (value.is_a?(Integer) && value > 0)
            raise ArgumentError, "max_events must be a positive Integer or nil (got #{value.inspect})."
          end

          @max_events_value = value
        end
      end

      def meta(value = NOT_SET)
        if value == NOT_SET
          @meta_value
        else
          @meta_value = value
        end
      end

      # Defines an event type without a class of its own. The block is its `check`, so it takes `max_events:`
      # (or `**options`) after the arguments and the cursor; `authorize:` is anything that
      # responds to `call(arguments, server_context:)`.
      def define(name:, title: nil, description: nil, input_schema: nil, payload_schema: nil, next_poll_ms: nil, max_events: nil, meta: nil, authorize: nil, &block)
        raise ArgumentError, "authorize must respond to call (got #{authorize.class})." unless authorize.nil? || authorize.respond_to?(:call)

        Class.new(self) do
          event_name name
          title title
          description description
          input_schema input_schema if input_schema
          payload_schema payload_schema if payload_schema
          next_poll_ms next_poll_ms
          max_events max_events
          meta meta
          define_singleton_method(:check, &block) if block
          define_singleton_method(:authorize) { |arguments, server_context: nil| authorize.call(arguments, server_context: server_context) } if authorize
        end
      end
    end
  end
end
