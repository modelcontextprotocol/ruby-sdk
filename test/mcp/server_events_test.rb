# frozen_string_literal: true

require "test_helper"

module MCP
  # The server side of the Events extension (SEP-3415), poll delivery: `events/list` and `events/poll`.
  class ServerEventsTest < ActiveSupport::TestCase
    include InitializeParamsTestHelper

    class IncidentCreated < EventType
      event_name "incident.created"
      title "Incident created"
      description "A new incident was opened"
      input_schema(properties: { service: { type: "string" } }, required: ["service"])
      payload_schema(properties: { id: { type: "string" } })
      next_poll_ms 2_000
      max_events 3

      LOG = ["i1", "i2", "i3", "i4", "i5"].freeze

      class << self
        attr_accessor :calls

        def authorize(_arguments, server_context:)
          true
        end

        def check(arguments, cursor, max_age_ms:, max_events:, server_context:)
          (self.calls ||= []) << { arguments: arguments, cursor: cursor, max_age_ms: max_age_ms, max_events: max_events }
          return Events::Batch.new(cursor: LOG.size.to_s) if cursor.nil?

          position = Integer(cursor)
          ids = LOG[position, max_events] || []
          events = ids.map { |id| Events::Occurrence.new(event_id: id, data: { id: id, service: arguments[:service] }, timestamp: Time.utc(2026, 1, 2, 3, 4, 5)) }

          Events::Batch.new(events: events, cursor: (position + ids.size).to_s, has_more: position + ids.size < LOG.size)
        end
      end
    end

    setup do
      IncidentCreated.calls = []
      @server = Server.new(name: "test", events: [IncidentCreated])
    end

    test "a batch takes true, false or nil for its flags and nothing else" do
      batch = Events::Batch.new(cursor: "c", truncated: nil, has_more: true)

      refute batch.truncated
      assert batch.has_more
      assert_raises(ArgumentError) { Events::Batch.new(cursor: "c", truncated: "false") }
      assert_raises(ArgumentError) { Events::Batch.new(cursor: "c", has_more: 0) }
    end

    test "the extension is advertised by server/discover exactly when events are served" do
      assert_equal({ Events::EXTENSION_ID => {} }, discover(@server).dig(:result, :capabilities, :extensions))
      assert_nil discover(Server.new(name: "plain")).dig(:result, :capabilities, :extensions)
    end

    test "a declaration in the stored capabilities is replaced by the computed one when events are served" do
      capabilities = { tools: {}, "extensions" => { Events::EXTENSION_ID => { listChanged: true } }, extensions: { "x/y" => {} } }
      server = Server.new(name: "declared", events: [IncidentCreated], capabilities: capabilities)

      assert_equal({ "x/y" => {}, Events::EXTENSION_ID => {} }, discover(server).dig(:result, :capabilities, :extensions))
    end

    test "a server that implements the methods itself keeps its handlers and its declaration" do
      server = Server.new(name: "custom", capabilities: { extensions: { Events::EXTENSION_ID => { listChanged: true } } })
      server.define_custom_method(method_name: "events/list") { |_params| { events: [{ name: "mine" }] } }
      server.define_custom_method(method_name: "events/poll") { |params| { events: [], cursor: params[:name] } }

      assert_equal({ Events::EXTENSION_ID => { listChanged: true } }, discover(server).dig(:result, :capabilities, :extensions))
      assert_equal [{ name: "mine" }], modern(server, "events/list").dig(:result, :events)
      assert_equal "anything", modern(server, "events/poll", name: "anything").dig(:result, :cursor)
      assert_nil server.events
      assert_raises(Server::MethodAlreadyDefinedError) { server.define_event(name: "late", description: "late", authorize: proc { true }) { |_arguments, _cursor, **| nil } }
    end

    test "an empty Array serves the extension with no event types" do
      server = Server.new(name: "empty", events: [])

      assert_equal({ Events::EXTENSION_ID => {} }, discover(server).dig(:result, :capabilities, :extensions))
      assert_equal [], modern(server, "events/list").dig(:result, :events)
    end

    test "a server without events answers the methods as not found" do
      plain = Server.new(name: "plain")

      ["events/list", "events/poll"].each do |method|
        assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, modern(plain, method, name: "incident.created").dig(:error, :code)
      end
    end

    test "the extension is not offered on the handshake lifecycle" do
      response = @server.handle({ jsonrpc: "2.0", id: 1, method: "initialize", params: initialize_params })
      listed = @server.handle({ jsonrpc: "2.0", id: 2, method: "events/list" })

      assert_nil response.dig(:result, :capabilities, :extensions)
      assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, listed.dig(:error, :code)
    end

    test "events/list describes each event type" do
      response = modern(@server, "events/list")

      assert_equal "complete", response.dig(:result, :resultType)
      assert_equal(
        [{
          name: "incident.created",
          title: "Incident created",
          description: "A new incident was opened",
          delivery: ["poll"],
          inputSchema: IncidentCreated.input_schema.to_h,
          payloadSchema: IncidentCreated.payload_schema.to_h,
        }],
        response.dig(:result, :events),
      )
      assert_equal ["service"], response.dig(:result, :events, 0, :inputSchema, :required)
    end

    test "events/list carries the title of an event type that has one" do
      server = Server.new(name: "titled")
      server.define_event(name: "titled", title: "Titled", description: "titled", authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }
      server.define_event(name: "untitled", description: "untitled", authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }

      events = modern(server, "events/list").dig(:result, :events)

      assert_equal "Titled", events[0][:title]
      refute events[1].key?(:title)
    end

    test "events/list is paginated" do
      server = Server.new(name: "paged", page_size: 1)
      server.define_event(name: "a", description: "a", authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }
      server.define_event(name: "b", description: "b", authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }

      first = modern(server, "events/list")
      second = modern(server, "events/list", cursor: first.dig(:result, :nextCursor))

      assert_equal ["a"], first.dig(:result, :events).map { |event| event[:name] }
      assert_equal ["b"], second.dig(:result, :events).map { |event| event[:name] }
      assert_nil second.dig(:result, :nextCursor)
    end

    test "a poll from now returns no events and a cursor to resume from" do
      result = modern(@server, "events/poll", name: "incident.created", arguments: { service: "api" }).fetch(:result)

      assert_equal({ resultType: "complete", events: [], cursor: "5", truncated: false, hasMore: false, nextPollMs: 2_000 }, result)
      assert_nil IncidentCreated.calls.last[:cursor]
    end

    test "an explicit null cursor is a poll from now as an absent one is" do
      result = modern(@server, "events/poll", name: "incident.created", arguments: { service: "api" }, cursor: nil).fetch(:result)

      assert_equal [], result[:events]
      assert_equal "5", result[:cursor]
    end

    test "a poll from a cursor returns the events after it, capped, with hasMore" do
      result = modern(@server, "events/poll", name: "incident.created", arguments: { service: "api" }, cursor: "0").fetch(:result)

      assert_equal ["i1", "i2", "i3"], result[:events].map { |event| event[:eventId] }
      assert_equal(
        { eventId: "i1", name: "incident.created", timestamp: "2026-01-02T03:04:05.000Z", data: { id: "i1", service: "api" } },
        result[:events].first,
      )
      assert_equal "3", result[:cursor]
      assert result[:hasMore]

      rest = modern(@server, "events/poll", name: "incident.created", arguments: { service: "api" }, cursor: result[:cursor]).fetch(:result)

      assert_equal ["i4", "i5"], rest[:events].map { |event| event[:eventId] }
      refute rest[:hasMore]
    end

    test "maxEvents lowers the limit and never raises the event type's own" do
      modern(@server, "events/poll", name: "incident.created", arguments: { service: "api" }, cursor: "0", maxEvents: 2)
      modern(@server, "events/poll", name: "incident.created", arguments: { service: "api" }, cursor: "0", maxEvents: 1_000_000)
      modern(@server, "events/poll", name: "incident.created", arguments: { service: "api" }, cursor: "0", maxAgeMs: 60_000)

      assert_equal [2, 3, 3], IncidentCreated.calls.map { |call| call[:max_events] }
      assert_equal [nil, nil, 60_000], IncidentCreated.calls.map { |call| call[:max_age_ms] }
    end

    test "an unknown event type is not found, whatever else the request carries" do
      error = modern(@server, "events/poll", name: "nope", arguments: "x", cursor: 1).fetch(:error)

      assert_equal Events::ErrorCodes::NOT_FOUND, error[:code]
      assert_equal({ kind: "event" }, error[:data])
    end

    test "malformed poll params are invalid params and never reach the event type" do
      valid = { name: "incident.created", arguments: { service: "api" } }
      [
        valid.merge(name: 1),
        valid.merge(arguments: "x"),
        valid.merge(arguments: {}),
        valid.merge(arguments: { service: 1 }),
        valid.merge(cursor: 5),
        valid.merge(cursor: "\xFF"),
        valid.merge(maxAgeMs: -1),
        valid.merge(maxAgeMs: "1"),
        valid.merge(maxEvents: 0),
        valid.merge(maxEvents: 1.5),
      ].each do |params|
        error = modern(@server, "events/poll", **params)[:error]

        assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, error && error[:code], params.inspect
      end
      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, modern_raw(@server, "events/poll", [1]).dig(:error, :code)
      assert_empty IncidentCreated.calls
    end

    test "authorize is asked on every poll and refuses with Forbidden" do
      asked = []
      server = Server.new(name: "guarded")
      server.define_event(
        name: "guarded",
        description: "guarded",
        authorize: ->(arguments, server_context:) {
          asked << [arguments, server_context.auth_info]
          arguments[:team] == "mine"
        },
      ) { |_arguments, _cursor, **| Events::Batch.new(cursor: "c") }

      allowed = modern(server, "events/poll", name: "guarded", arguments: { team: "mine" })
      refused = modern(server, "events/poll", name: "guarded", arguments: { team: "theirs" })

      assert_equal "c", allowed.dig(:result, :cursor)
      assert_equal Events::ErrorCodes::FORBIDDEN, refused.dig(:error, :code)
      assert_equal({}, refused.dig(:error, :data))
      assert_equal [[{ team: "mine" }, nil], [{ team: "theirs" }, nil]], asked
    end

    test "an error an event type raises reaches the client with its code and data" do
      server = Server.new(name: "raising")
      server.define_event(name: "limited", description: "limited", authorize: proc { true }) do |_arguments, _cursor, **|
        raise Events::Error.resource_exhausted("Too many subscriptions", limit: "subscriptions", max: 10)
      end
      server.define_event(name: "unsupported", description: "unsupported", authorize: proc { true }) do |_arguments, _cursor, **|
        raise Events::Error.unsupported("No replay for this event", feature: "replay")
      end

      error = modern(server, "events/poll", name: "limited").fetch(:error)
      unsupported = modern(server, "events/poll", name: "unsupported").fetch(:error)

      assert_equal Events::ErrorCodes::RESOURCE_EXHAUSTED, error[:code]
      assert_equal "Too many subscriptions", error[:message]
      assert_equal({ limit: "subscriptions", max: 10 }, error[:data])
      assert_equal Events::ErrorCodes::UNSUPPORTED, unsupported[:code]
      assert_equal({ feature: "replay" }, unsupported[:data])
    end

    test "an exception an event type raises is reported and answered without its message" do
      server = Server.new(name: "failing")
      server.define_event(name: "failing", description: "failing", authorize: proc { true }) { |_arguments, _cursor, **| raise "password=hunter2" }
      reported = []
      server.configuration.exception_reporter = ->(error, _context) { reported << error.message }

      response = modern(server, "events/poll", name: "failing")

      assert_equal JsonRpcHandler::ErrorCode::INTERNAL_ERROR, response.dig(:error, :code)
      refute_includes response.to_json, "hunter2"
      assert_equal ["password=hunter2"], reported
    end

    test "maxAgeMs holds for an event type that does not apply it itself" do
      now = Time.now
      server = Server.new(name: "aged")
      server.define_event(name: "aged", description: "aged", authorize: proc { true }) do |_arguments, cursor, **|
        events = if cursor
          [
            Events::Occurrence.new(event_id: "old", data: {}, timestamp: now - 3_600),
            Events::Occurrence.new(event_id: "older", data: {}, timestamp: (now - 7_200).utc.iso8601),
            Events::Occurrence.new(event_id: "recent", data: {}, timestamp: now - 5),
          ]
        end

        Events::Batch.new(events: events || [], cursor: "c")
      end

      bounded = modern(server, "events/poll", name: "aged", cursor: "c", maxAgeMs: 60_000).fetch(:result)
      unbounded = modern(server, "events/poll", name: "aged", cursor: "c").fetch(:result)

      assert_equal ["recent"], bounded[:events].map { |event| event[:eventId] }
      assert bounded[:truncated]
      assert_equal ["old", "older", "recent"], unbounded[:events].map { |event| event[:eventId] }
      refute unbounded[:truncated]
    end

    test "maxAgeMs holds when it reaches back before the epoch" do
      server = Server.new(name: "aged")
      server.define_event(name: "aged", description: "aged", authorize: proc { true }) do |_arguments, _cursor, **|
        events = [1900, 1965].map { |year| Events::Occurrence.new(event_id: year.to_s, data: {}, timestamp: Time.utc(year)) }
        Events::Batch.new(events: events, cursor: "c")
      end
      since_1950 = ((Time.now - Time.utc(1950)) * 1000).to_i

      result = modern(server, "events/poll", name: "aged", cursor: "c", maxAgeMs: since_1950).fetch(:result)

      assert_equal ["1965"], result[:events].map { |event| event[:eventId] }
      assert result[:truncated]
    end

    test "a maxAgeMs beyond the ceiling bounds nothing" do
      ages = []
      server = Server.new(name: "aged")
      server.define_event(name: "aged", description: "aged", authorize: proc { true }) do |_arguments, _cursor, max_age_ms:, **|
        ages << max_age_ms
        Events::Batch.new(events: [Events::Occurrence.new(event_id: "old", data: {}, timestamp: Time.at(0))], cursor: "c")
      end

      result = modern(server, "events/poll", name: "aged", cursor: "c", maxAgeMs: Events::MAX_AGE_MS_CEILING + 1).fetch(:result)

      assert_equal ["old"], result[:events].map { |event| event[:eventId] }
      refute result[:truncated]
      assert_equal [nil], ages
    end

    test "authorize and check of a poll each get a server_context of their own" do
      seen = []
      configured = { tenant: "a" }
      server = Server.new(name: "contexts", server_context: configured)
      server.define_event(
        name: "contexts",
        description: "contexts",
        authorize: ->(_arguments, server_context:) {
          seen << server_context.to_h.dup
          server_context[:written_by_authorize] = true
        },
      ) do |_arguments, _cursor, max_events:, server_context:|
        seen << server_context.to_h.dup
        server_context[:written_by_check] = true
        Events::Batch.new(cursor: "c")
      end

      2.times { modern(server, "events/poll", name: "contexts") }

      assert_equal [[:tenant]] * 4, seen.map { |context| context.keys - [:_meta] }
      assert_equal({ tenant: "a" }, configured)
    end

    test "arguments with more elements than tool arguments may have are invalid params, before authorize" do
      asked = 0
      server = Server.new(name: "limited", configuration: Configuration.new(max_tool_call_argument_elements: 10))
      server.define_event(
        name: "limited",
        description: "limited",
        input_schema: { properties: { ids: { type: "array" } } },
        authorize: ->(_arguments, server_context:) { (asked += 1) && false },
      ) { |_arguments, _cursor, **| flunk }

      within = modern(server, "events/poll", name: "limited", arguments: { ids: [1] * 8 })
      beyond = modern(server, "events/poll", name: "limited", arguments: { ids: [1] * 20 })

      assert_equal Events::ErrorCodes::FORBIDDEN, within.dig(:error, :code)
      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, beyond.dig(:error, :code)
      assert_equal "arguments contain more than the maximum of 10 elements", beyond.dig(:error, :message)
      assert_equal 1, asked
    end

    test "check is called with the keywords it declares" do
      seen = {}
      server = Server.new(name: "signatures")
      server.define_event(name: "positional", description: "positional", authorize: proc { true }) do |arguments, cursor, max_events:|
        seen[:positional] = [arguments, cursor, max_events]
        Events::Batch.new(cursor: "c")
      end
      server.define_event(name: "rest", description: "rest", authorize: proc { true }) do |_arguments, _cursor, **options|
        seen[:rest] = options.keys.sort
        Events::Batch.new(cursor: "c")
      end
      server.define_event(name: "some", description: "some", authorize: proc { true }) do |_arguments, _cursor, max_events:|
        seen[:some] = max_events
        Events::Batch.new(cursor: "c")
      end

      ["positional", "rest", "some"].each { |name| modern(server, "events/poll", name: name, cursor: "c", maxEvents: 7) }

      assert_equal({ positional: [{}, "c", 7], rest: [:max_age_ms, :max_events, :server_context], some: 7 }, seen)
    end

    test "an occurrence takes a Time or an ISO 8601 String as its timestamp" do
      assert_equal "2026-01-02T03:04:05Z", Events::Occurrence.new(event_id: "e", data: {}, timestamp: "2026-01-02T03:04:05Z").to_h("n")[:timestamp]
      assert_raises(ArgumentError) { Events::Occurrence.new(event_id: "e", data: {}, timestamp: "yesterday") }
      assert_raises(ArgumentError) { Events::Occurrence.new(event_id: "e", data: {}, timestamp: 1_700_000_000) }
      assert_raises(ArgumentError) { Events::Occurrence.new(event_id: "", data: {}) }
      assert_raises(ArgumentError) { Events::Occurrence.new(event_id: "e", data: "x") }
    end

    test "an occurrence leaves the Time it was given as it is" do
      local = Time.new(2026, 1, 2, 12, 4, 5, "+09:00").freeze

      assert_equal "2026-01-02T03:04:05.000Z", Events::Occurrence.new(event_id: "e", data: {}, timestamp: local).to_h("n")[:timestamp]
      assert_equal 9 * 3_600, local.utc_offset
    end

    test "a batch that breaks what a poll promises is an internal error, not passed on" do
      event = Events::Occurrence.new(event_id: "e", data: {})
      {
        "not a batch" => ->(_arguments, _cursor, **) { { events: [] } },
        "events for a poll from now" => ->(_arguments, cursor, **) { Events::Batch.new(events: cursor.nil? ? [event] : [], cursor: "c") },
        "more events than the limit" => ->(_arguments, _cursor, **) { Events::Batch.new(events: [event] * 3, cursor: "c") },
      }.each do |label, check|
        server = Server.new(name: "broken")
        server.define_event(name: "broken", description: "broken", max_events: 2, authorize: proc { true }, &check)
        reported = []
        server.configuration.exception_reporter = ->(error, _context) { reported << error.message }

        error = modern(server, "events/poll", name: "broken", cursor: label == "events for a poll from now" ? nil : "c").fetch(:error)

        assert_equal JsonRpcHandler::ErrorCode::INTERNAL_ERROR, error[:code], label
        assert_equal 1, reported.size, label
        assert_match(/broken check returned/, reported.first, label)
      end
    end

    test "an event type without a position to resume from delivers its events with a nil cursor" do
      server = Server.new(name: "recent")
      old = Events::Occurrence.new(event_id: "old", data: {}, timestamp: Time.now - 3_600)
      server.define_event(name: "recent", description: "recent", authorize: proc { true }) do |_arguments, _cursor, **|
        Events::Batch.new(events: [old, Events::Occurrence.new(event_id: "new", data: {})], cursor: nil, truncated: true)
      end

      result = modern(server, "events/poll", name: "recent", maxAgeMs: 1_000).fetch(:result)

      assert_equal ["old", "new"], result[:events].map { |event| event[:eventId] }
      assert_nil result.fetch(:cursor)
      refute result[:truncated]
    end

    test "an event that cannot be written as JSON is left out of a poll, which then reports a gap" do
      server = Server.new(name: "binary")
      reported = []
      server.configuration.exception_reporter = ->(error, _context) { reported << error.class }
      server.define_event(name: "binary", description: "binary", authorize: proc { true }) do |_arguments, _cursor, **|
        events = [{ text: "\xFF".b }, { text: "fine" }].each_with_index.map { |data, index| Events::Occurrence.new(event_id: "e#{index}", data: data) }
        Events::Batch.new(events: events, cursor: "2")
      end

      result = modern(server, "events/poll", name: "binary", cursor: "0").fetch(:result)

      assert_equal ["e1"], result[:events].map { |event| event[:eventId] }
      assert_equal ["2", true], [result[:cursor], result[:truncated]]
      assert_equal [JSON::GeneratorError], reported
    end

    test "an event that the JSON generator refuses is left out of a poll even when to_json accepts it" do
      server = Server.new(name: "lenient")
      reported = []
      server.configuration.exception_reporter = ->(error, _context) { reported << error.class }
      server.define_event(name: "lenient", description: "lenient", authorize: proc { true }) do |_arguments, _cursor, **|
        events = [{ value: Float::NAN }, { value: 1.5 }].each_with_index.map { |data, index| Events::Occurrence.new(event_id: "e#{index}", data: data) }
        Events::Batch.new(events: events, cursor: "2")
      end
      Array.any_instance.stubs(:to_json).returns("[]")

      result = modern(server, "events/poll", name: "lenient", cursor: "0").fetch(:result)

      assert_equal ["e1"], result[:events].map { |event| event[:eventId] }
      assert_equal ["2", true], [result[:cursor], result[:truncated]]
      assert_equal [JSON::GeneratorError], reported
    end

    test "an event that to_json refuses is left out of a poll even when the JSON generator accepts it" do
      server = Server.new(name: "strict")
      reported = []
      server.configuration.exception_reporter = ->(error, _context) { reported << error.class }
      server.define_event(name: "strict", description: "strict", authorize: proc { true }) do |_arguments, _cursor, **|
        Events::Batch.new(events: [Events::Occurrence.new(event_id: "e0", data: { value: 1.5 })], cursor: "1")
      end
      Array.any_instance.stubs(:to_json).raises(ArgumentError)

      result = modern(server, "events/poll", name: "strict", cursor: "0").fetch(:result)

      assert_equal [[], "1", true], [result[:events], result[:cursor], result[:truncated]]
      assert_equal [ArgumentError], reported
    end

    test "event data nested as deep as an answer can hold is delivered, and deeper data is left out" do
      server = Server.new(name: "nested")
      server.configuration.exception_reporter = ->(_error, _context) {}
      nested = ->(depth) { depth.times.reduce({}) { |inner, _| { inner: inner } } }
      depths = (90..102).to_a
      server.define_event(name: "nested", description: "nested", authorize: proc { true }) do |_arguments, cursor, **|
        Events::Batch.new(events: [Events::Occurrence.new(event_id: "e", data: nested.call(Integer(cursor)))], cursor: "done")
      end

      poll = ->(depth, id) { { jsonrpc: "2.0", id: id, method: "events/poll", params: { name: "nested", cursor: depth.to_s, _meta: envelope } } }
      answers = depths.map { |depth| JSON.parse(server.handle_json(poll.call(depth, 1).to_json)) }
      batched = depths.flat_map { |depth| JSON.parse(server.handle_json([poll.call(depth, 1), poll.call(depth, 2)].to_json)) }

      assert_empty((answers + batched).select { |answer| answer["error"] })
      assert_equal answers.flat_map { |answer| [answer.dig("result", "events").size] * 2 }, batched.map { |answer| answer.dig("result", "events").size }
      delivered = answers.map { |answer| answer.dig("result", "events").size }
      assert_equal delivered.sort.reverse, delivered
      assert_equal [1, 0], [delivered.first, delivered.last]
      assert_equal delivered.map(&:zero?), answers.map { |answer| answer.dig("result", "truncated") }
    end

    test "an event type without authorize is refused when it is registered" do
      open = Class.new(EventType) do
        event_name "open"
        description "open"
        define_singleton_method(:check) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }
      end

      error = assert_raises(ArgumentError) { Server.new(name: "bad", events: [open]) }
      assert_equal "Event type open must implement authorize.", error.message
      assert_raises(AbstractMethodError) { open.authorize({}) }

      server = Server.new(name: "bad")
      error = assert_raises(ArgumentError) { server.define_event(name: "open", description: "open") { |_arguments, _cursor, **| nil } }
      assert_equal "Event type open must implement authorize.", error.message

      base = Class.new(EventType) { define_singleton_method(:authorize) { |_arguments, server_context: nil| true } }
      inherited = Class.new(base) do
        event_name "inherited"
        description "inherited"
        define_singleton_method(:check) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }
      end
      assert_equal [inherited], Server.new(name: "inherited", events: [inherited]).events
    end

    test "truncated and a nil cursor are passed on, and the default interval applies" do
      server = Server.new(name: "gaps")
      server.define_event(name: "no_history", description: "no_history", authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }
      server.define_event(name: "gap", description: "gap", authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: "fresh", truncated: true, next_poll_ms: 250) }

      no_history = modern(server, "events/poll", name: "no_history").fetch(:result)
      gap = modern(server, "events/poll", name: "gap", cursor: "stale").fetch(:result)

      assert_nil no_history.fetch(:cursor)
      assert_equal Events::DEFAULT_NEXT_POLL_MS, no_history[:nextPollMs]
      assert gap[:truncated]
      assert_equal 250, gap[:nextPollMs]
    end

    test "a request of the extension sent without an id is not run" do
      assert_nil @server.handle({ jsonrpc: "2.0", method: "events/poll", params: { name: "incident.created", arguments: { service: "api" }, _meta: envelope } })
      assert_empty IncidentCreated.calls
    end

    test "event types are registered by class, by define_event, and refused when they cannot be served" do
      server = Server.new(name: "registry", events: [IncidentCreated])
      defined = server.define_event(name: "second", description: "second", authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }

      assert_equal [IncidentCreated, defined], server.events
      assert_nil Server.new(name: "none").events
      assert_raises(ArgumentError) { server.define_event(name: "second", description: "second", authorize: proc { true }) { |_arguments, _cursor, **| nil } }
      assert_raises(ArgumentError) { Server.new(name: "bad", events: [Class.new(EventType)]) }
      error = assert_raises(ArgumentError) { Server.new(name: "bad", events: [Class.new(EventType) { event_name "no_check" }]) }
      assert_equal "Event type no_check must implement check.", error.message
      error = assert_raises(ArgumentError) { server.define_event(name: "unlimited", description: "d", authorize: proc { true }) { |_arguments, _cursor| nil } }
      assert_equal(
        "The check of event type unlimited must take max_events: (or **options): a poll may ask for fewer events than are waiting.",
        error.message,
      )
      error = assert_raises(ArgumentError) { server.define_event(name: "undescribed", authorize: proc { true }) { |_arguments, _cursor, **| nil } }
      assert_equal "Event type undescribed must have a description.", error.message
      error = assert_raises(ArgumentError) { server.define_event(name: "mistitled", title: :symbol, description: "d", authorize: proc { true }) { |_arguments, _cursor, **| nil } }
      assert_equal "The title of event type mistitled must be a String.", error.message
      assert_raises(ArgumentError) { Server.new(name: "bad", events: ["incident.created"]) }
      assert_raises(ArgumentError) { Server.new(name: "bad", events: IncidentCreated) }
    end

    test "define_event makes a server offer the extension" do
      server = Server.new(name: "late")
      server.define_event(name: "late", description: "late", authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }

      assert_equal({ Events::EXTENSION_ID => {} }, discover(server).dig(:result, :capabilities, :extensions))
    end

    test "a define_event that is refused does not make a server offer the extension" do
      server = Server.new(name: "refused")

      assert_raises(ArgumentError) { server.define_event(name: "no_check", description: "no_check", authorize: proc { true }) }
      assert_raises(ArgumentError) { server.define_event(name: "", authorize: proc { true }) { |_arguments, _cursor, **| nil } }
      assert_raises(ArgumentError) { server.define_event(name: "guarded", description: "guarded", authorize: true) { |_arguments, _cursor, **| nil } }
      assert_nil server.events
      assert_nil discover(server).dig(:result, :capabilities, :extensions)
      assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, modern(server, "events/list").dig(:error, :code)
    end

    private

    def envelope
      {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {},
      }
    end

    def modern(server, method, **params)
      modern_raw(server, method, params.merge(_meta: envelope))
    end

    def modern_raw(server, method, params)
      server.handle({ jsonrpc: "2.0", id: 1, method: method, params: params })
    end

    def discover(server)
      modern(server, "server/discover")
    end
  end
end
