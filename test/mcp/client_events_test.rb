# frozen_string_literal: true

require "test_helper"
require "open3"
require "tempfile"
require "faraday"
require "rack"
require "mcp/client/http"
require "mcp/client"

module MCP
  # The client side of the Events extension (SEP-3415), poll delivery, against the SDK's own server over
  # the Streamable HTTP transport: the Faraday test adapter hands each request to the server transport.
  class ClientEventsTest < ActiveSupport::TestCase
    LOG = ["d1", "d2", "d3", "d4", "d5"].freeze

    setup do
      @server = Server.new(name: "events_server")
      @polls = []
      polls = @polls
      @server.define_event(
        name: "deploy.finished",
        description: "A deploy finished",
        input_schema: { properties: { region: { type: "string", "x-mcp-header": "Region" } } },
        max_events: 2,
        next_poll_ms: 3_000,
        authorize: proc { true },
      ) do |arguments, cursor, max_events:, max_age_ms:|
        polls << { arguments: arguments, cursor: cursor, max_age_ms: max_age_ms }
        next Events::Batch.new(cursor: "0") if cursor.nil?

        position = Integer(cursor)
        ids = LOG[position, max_events] || []
        events = ids.map { |id| Events::Occurrence.new(event_id: id, data: { id: id }) }

        Events::Batch.new(events: events, cursor: (position + ids.size).to_s, has_more: position + ids.size < LOG.size)
      end
      @requests = []
      @server_transports = []
      @client = client_for(@server)
      @client.connect(mode: :modern)
    end

    teardown do
      @server_transports.each(&:close)
    end

    test "the client alone, loaded without the rest of the library, knows the error code it compares a refusal with" do
      lib = File.expand_path("../../lib", __dir__)
      script = 'require "mcp/client"; abort("missing") unless MCP::ErrorCodes::HEADER_MISMATCH'

      _stdout, stderr, status = Open3.capture3({ "RUBYOPT" => nil }, RbConfig.ruby, "-I", lib, "-e", script)

      assert_predicate status, :success?, stderr
    end

    test "events_capability reports what the server advertised" do
      assert_equal({}, @client.events_capability)
    end

    test "nothing is sent to a server that has not advertised the extension" do
      client = client_for(Server.new(name: "plain"))
      client.connect(mode: :modern)
      sent = @requests.size

      assert_nil client.events_capability
      error = assert_raises(Client::EventsNotAdvertisedError) { client.list_events }
      assert_raises(Client::EventsNotAdvertisedError) { client.poll_events(name: "deploy.finished") }
      assert_raises(Client::EventsNotAdvertisedError) { client.watch_events(name: "deploy.finished") { |_batch| flunk } }
      assert_match(/\AThe server has not advertised io\.modelcontextprotocol\/events;/, error.message)
      assert_equal sent, @requests.size
    end

    test "a client that is not connected is told so, before it connects and after it closes" do
      client = client_for(@server)
      sent = @requests.size
      before = assert_raises(Client::EventsNotAdvertisedError) { client.poll_events(name: "deploy.finished") }
      @client.transport.close

      listing = assert_raises(Client::EventsNotAdvertisedError) { @client.list_events }
      polling = assert_raises(Client::EventsNotAdvertisedError) { @client.poll_events(name: "deploy.finished") }

      [before, listing, polling].each do |error|
        assert_equal "The client is not connected; connect on the 2026-07-28 lifecycle to a server that serves events.", error.message
      end
      assert_equal sent, @requests.size
    end

    test "a custom transport that does not say whether it is connected keeps the message about the server" do
      transport = Class.new do
        def modern?
          false
        end
      end.new

      error = assert_raises(Client::EventsNotAdvertisedError) { Client.new(transport: transport).list_events }

      assert_match(/\AThe server has not advertised/, error.message)
    end

    test "nothing is sent on a connection made with initialize, whatever that server advertised" do
      sent = []
      stubs = Faraday::Adapter::Test::Stubs.new do |stub|
        stub.post("/") do |env|
          message = JSON.parse(env.request_body)
          sent << message["method"]
          next [202, {}, ""] unless message.key?("id")

          result = {
            protocolVersion: "2025-11-25",
            capabilities: { extensions: { Events::EXTENSION_ID => {} } },
            serverInfo: { name: "other", version: "1" },
          }
          [200, { "Content-Type" => "application/json" }, { jsonrpc: "2.0", id: message["id"], result: result }.to_json]
        end
      end
      client = Client.new(transport: Client::HTTP.new(url: "http://example.com") { |faraday| faraday.adapter(:test, stubs) })
      client.connect(mode: :legacy)

      assert_nil client.events_capability
      error = assert_raises(Client::EventsNotAdvertisedError) { client.list_events }
      assert_raises(Client::EventsNotAdvertisedError) { client.poll_events(name: "deploy.finished") }
      assert_match(/\AThe server has not advertised/, error.message)
      assert_equal ["initialize", "notifications/initialized"], sent
    end

    test "list_events returns the event type descriptors" do
      page = @client.list_events

      assert_equal ["deploy.finished"], page.events.map { |event| event["name"] }
      assert_equal ["poll"], page.events.first["delivery"]
      assert_equal "Region", page.events.first.dig("inputSchema", "properties", "region", "x-mcp-header")
      assert_nil page.next_cursor
      assert_predicate page, :frozen?
    end

    test "list_events leaves out an event type whose header annotations are invalid" do
      @server.define_event(
        name: "broken",
        description: "broken",
        input_schema: { properties: { one: { type: "string", "x-mcp-header": "Region" }, two: { type: "string", "x-mcp-header": "REGION" } } },
        authorize: proc { true },
      ) { |_arguments, _cursor, **| Events::Batch.new(cursor: nil) }
      warnings = []
      @client.stubs(:warn).with { |message| warnings << message }

      assert_equal ["deploy.finished"], @client.list_events.events.map { |event| event["name"] }
      assert_equal 1, warnings.size
      assert_includes warnings.first, "broken"
    end

    test "poll_events reads from now and then from the cursor" do
      start = @client.poll_events(name: "deploy.finished")
      batch = @client.poll_events(name: "deploy.finished", cursor: start.cursor)

      assert_equal [[], "0", false, false, 3_000], [start.events, start.cursor, start.truncated, start.has_more, start.next_poll_ms]
      assert_equal ["d1", "d2"], batch.events.map { |event| event["eventId"] }
      assert_equal "deploy.finished", batch.events.first["name"]
      assert_equal({ "id" => "d1" }, batch.events.first["data"])
      assert_equal "2", batch.cursor
      assert batch.has_more
    end

    test "poll_events sends Mcp-Name and mirrors an annotated argument once the event types are listed" do
      @client.list_events
      @client.poll_events(name: "deploy.finished", arguments: { region: "us-west1" })

      headers = @requests.last[:headers]

      assert_equal "events/poll", headers["Mcp-Method"]
      assert_equal "deploy.finished", headers["Mcp-Name"]
      assert_equal "us-west1", headers["Mcp-Param-Region"]
      assert_equal [{ region: "us-west1" }], @polls.map { |poll| poll[:arguments] }
    end

    test "a poll refused for its headers lists the event types again and is sent once more" do
      batch = @client.poll_events(name: "deploy.finished", arguments: { region: "us-west1" })

      assert_equal "0", batch.cursor
      assert_equal ["events/poll", "events/list", "events/poll"], @requests.last(3).map { |request| request[:method] }
      assert_nil @requests[-3][:headers]["Mcp-Param-Region"]
      assert_equal "us-west1", @requests.last[:headers]["Mcp-Param-Region"]
    end

    test "poll_events passes the server's errors on" do
      error = assert_raises(Client::ServerError) { @client.poll_events(name: "nope") }

      assert_equal Events::ErrorCodes::NOT_FOUND, error.code
      assert_equal({ "kind" => "event" }, error.data)
    end

    test "watch_events yields the batches and polls again at once while more are waiting" do
      waits = []
      batches = []
      @client.stubs(:wait_for_next_events_poll).with { |seconds, _cancellation| waits << seconds }

      @client.watch_events(name: "deploy.finished", cursor: "0", max_age_ms: 60_000) do |batch|
        batches << batch
        break if batch.cursor == "5"
      end

      assert_equal [["d1", "d2"], ["d3", "d4"], ["d5"]], batches.map { |batch| batch.events.map { |event| event["eventId"] } }
      assert_equal ["2", "4", "5"], batches.map(&:cursor)
      assert_empty waits
      assert_equal [60_000, 60_000, 60_000], @polls.map { |poll| poll[:max_age_ms] }
    end

    test "watch_events yields a batch that only moves the cursor, so the application can keep it" do
      batches = []
      @client.stubs(:wait_for_next_events_poll).with { |_seconds, _cancellation| raise StopIteration }

      assert_raises(StopIteration) { @client.watch_events(name: "deploy.finished") { |batch| batches << batch } }

      assert_equal [[[], "0"]], batches.map { |batch| [batch.events, batch.cursor] }
    end

    test "watch_events waits for the server's interval, never less than the floor, and yields nothing when nothing moved" do
      waits = []
      yielded = []
      @client.stubs(:wait_for_next_events_poll).with do |seconds, _cancellation|
        waits << seconds
        raise StopIteration if waits.size == 2

        true
      end

      assert_raises(StopIteration) do
        @client.watch_events(name: "deploy.finished", cursor: "5", poll_interval_floor: 10) { |batch| yielded << batch }
      end
      @client.stubs(:wait_for_next_events_poll).with do |seconds, _cancellation|
        waits << seconds
        raise StopIteration
      end
      assert_raises(StopIteration) { @client.watch_events(name: "deploy.finished", cursor: "5") { |batch| yielded << batch } }

      assert_empty yielded
      assert_equal [10, 10], waits.first(2)
      assert_in_delta(3.0, waits.last)
    end

    test "watch_events bounds the interval a server may ask for" do
      @server.define_event(name: "sleepy", description: "sleepy", next_poll_ms: 10**12, authorize: proc { true }) { |_arguments, _cursor, **| Events::Batch.new(cursor: "c") }
      waits = []
      @client.stubs(:wait_for_next_events_poll).with do |seconds, _cancellation|
        waits << seconds
        raise StopIteration
      end

      assert_raises(StopIteration) { @client.watch_events(name: "sleepy", cursor: "c") { |_batch| nil } }
      assert_raises(StopIteration) { @client.watch_events(name: "sleepy", cursor: "c", max_poll_interval: 5) { |_batch| nil } }

      assert_equal [Client::Events::DEFAULT_MAX_POLL_INTERVAL, 5], waits
    end

    test "watch_events waits before polling again when the server reports more events but delivers nothing" do
      polls = 0
      @server.define_event(name: "stuck", description: "stuck", authorize: proc { true }) do |_arguments, _cursor, **|
        polls += 1
        Events::Batch.new(cursor: "c", has_more: true)
      end
      waits = []
      @client.stubs(:wait_for_next_events_poll).with do |seconds, _cancellation|
        waits << seconds
        raise StopIteration if waits.size == 3

        true
      end

      assert_raises(StopIteration) { @client.watch_events(name: "stuck", cursor: "c", poll_interval_floor: 2) { |_batch| flunk } }

      assert_equal [2, 2, 2], waits
      assert_equal 3, polls
    end

    test "watch_events limits how many polls it sends in a row without waiting" do
      position = 0
      @server.define_event(name: "endless", description: "endless", authorize: proc { true }) do |_arguments, _cursor, **|
        position += 1
        Events::Batch.new(events: [Events::Occurrence.new(event_id: "e#{position}", data: {})], cursor: position.to_s, has_more: true)
      end
      @client.stubs(:wait_for_next_events_poll).with { |_seconds, _cancellation| raise StopIteration }
      yielded = 0

      assert_raises(StopIteration) { @client.watch_events(name: "endless", cursor: "0") { |_batch| yielded += 1 } }

      assert_equal Client::Events::MAX_IMMEDIATE_POLLS, yielded
    end

    test "watch_events drops an event it already yielded and yields a batch that reports a gap" do
      served = 0
      @server.define_event(name: "repeating", description: "repeating", authorize: proc { true }) do |_arguments, cursor, **|
        served += 1
        next Events::Batch.new(cursor: "c") if cursor.nil?

        Events::Batch.new(events: [Events::Occurrence.new(event_id: "same", data: {})], cursor: "c", truncated: served == 3)
      end
      @client.stubs(:wait_for_next_events_poll)
      batches = []

      @client.watch_events(name: "repeating", cursor: "c") do |batch|
        batches << batch
        break if batches.size == 2
      end

      assert_equal [["same"], []], batches.map { |batch| batch.events.map { |event| event["eventId"] } }
      assert_equal [false, true], batches.map(&:truncated)
      assert_equal 3, served
    end

    test "watch_events stops sending max_age_ms once the backlog of the first poll is read" do
      polls = @polls
      @client.stubs(:wait_for_next_events_poll).with do |_seconds, _cancellation|
        raise StopIteration if polls.size == 3

        true
      end

      assert_raises(StopIteration) { @client.watch_events(name: "deploy.finished", cursor: "2", max_age_ms: 60_000) { |_batch| nil } }

      assert_equal [60_000, 60_000, nil], @polls.map { |poll| poll[:max_age_ms] }
    end

    test "watch_events remembers an event id by its digest, whatever its length" do
      seen = {}

      refute @client.send(:already_seen_event?, seen, "e" * 100_000)
      assert @client.send(:already_seen_event?, seen, "e" * 100_000)
      refute @client.send(:already_seen_event?, seen, "f" * 100_000)
      assert_equal [32, 32], seen.keys.map(&:bytesize)
    end

    test "watch_events waits out a poll that failed for a reason waiting may cure, each time longer" do
      failing_polls(2) { Client::RequestHandlerError.new("connection lost", {}, error_type: :internal_error) }
      waits = []
      @client.stubs(:wait_for_next_events_poll).with { |seconds, _cancellation| waits << seconds }
      batches = []

      @client.watch_events(name: "deploy.finished", cursor: "0") do |batch|
        batches << batch
        break
      end

      assert_equal ["d1", "d2"], batches.first.events.map { |event| event["eventId"] }
      assert_equal 2, waits.size
      assert_includes Client::Events::WATCH_RETRY_DELAY, waits[0]
      assert_in_delta waits[0] * 2, waits[1]
    end

    test "watch_events waits out an internal error of the server" do
      failing_polls(1) { Client::ServerError.new("Internal error", code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR) }
      waits = []
      @client.stubs(:wait_for_next_events_poll).with { |seconds, _cancellation| waits << seconds }
      batches = []

      @client.watch_events(name: "deploy.finished", cursor: "0") do |batch|
        batches << batch
        break
      end

      assert_equal ["d1", "d2"], batches.first.events.map { |event| event["eventId"] }
      assert_equal 1, waits.size
    end

    test "watch_events raises an error of the server that says the request is at fault" do
      failing_polls(1) { Client::ServerError.new("Invalid params", code: JsonRpcHandler::ErrorCode::INVALID_PARAMS) }
      @client.stubs(:wait_for_next_events_poll).never

      error = assert_raises(Client::ServerError) { @client.watch_events(name: "deploy.finished", cursor: "0") { |_batch| flunk } }

      assert_equal JsonRpcHandler::ErrorCode::INVALID_PARAMS, error.code
    end

    test "watch_events asks for the event types again when the list fails while it looks for the one it polls" do
      failing_polls(1) { Client::ServerError.new("Event type not found", code: Events::ErrorCodes::NOT_FOUND) }
      failing_requests("events/list", 1) { Client::RequestHandlerError.new("connection lost", {}, error_type: :internal_error) }
      waits = []
      @client.stubs(:wait_for_next_events_poll).with { |seconds, _cancellation| waits << seconds }
      batches = []

      @client.watch_events(name: "deploy.finished", cursor: "0") do |batch|
        batches << batch
        break
      end

      assert_equal ["d1", "d2"], batches.first.events.map { |event| event["eventId"] }
      assert_equal 1, waits.size
      # The requests that reached the server: the list is asked for again before the poll is.
      assert_equal ["events/list", "events/poll"], @requests.map { |request| request[:method] }.last(2)
    end

    test "watch_events raises the refusal when the list, asked for again, does not offer the event type" do
      failing_requests("events/list", 2) { Client::RequestHandlerError.new("connection lost", {}, error_type: :internal_error) }
      waits = []
      @client.stubs(:wait_for_next_events_poll).with { |seconds, _cancellation| waits << seconds }

      error = assert_raises(Client::ServerError) { @client.watch_events(name: "gone") { |_batch| flunk } }

      assert_equal Events::ErrorCodes::NOT_FOUND, error.code
      assert_equal 2, waits.size
      assert_equal ["events/poll", "events/list"], @requests.map { |request| request[:method] }.last(2)
    end

    test "watch_events returns when it is cancelled while it waits to ask for the event types again" do
      cancellation = Cancellation.new(request_id: "watch")
      failing_requests("events/list", 1) { Client::RequestHandlerError.new("connection lost", {}, error_type: :internal_error) }
      @client.stubs(:wait_for_next_events_poll).with do |_seconds, _cancellation|
        cancellation.cancel(reason: "done")
        true
      end

      assert_nil(@client.watch_events(name: "gone", cancellation: cancellation) { |_batch| flunk })
      assert_equal "events/poll", @requests.map { |request| request[:method] }.last
    end

    test "watch_events lists the event types again when the server does not know the one it polls, once" do
      failing_polls(1) { Client::ServerError.new("Event type not found", code: Events::ErrorCodes::NOT_FOUND) }
      batches = []

      @client.watch_events(name: "deploy.finished", cursor: "0") do |batch|
        batches << batch
        break
      end
      gone = assert_raises(Client::ServerError) { @client.watch_events(name: "gone") { |_batch| flunk } }

      assert_equal 1, batches.size
      assert_equal Events::ErrorCodes::NOT_FOUND, gone.code
      assert_equal ["events/list", "events/poll", "events/poll", "events/list"], @requests.map { |request| request[:method] }.last(4)
    end

    test "watch_events raises a refusal that waiting does not cure" do
      failing_polls(1) { Client::RequestHandlerError.new("forbidden", {}, error_type: :forbidden) }
      @client.stubs(:wait_for_next_events_poll).never

      error = assert_raises(Client::RequestHandlerError) { @client.watch_events(name: "deploy.finished") { |_batch| flunk } }

      assert_equal :forbidden, error.error_type
    end

    test "watch_events raises an answer that is over the limit on a message's size, which waiting does not cure" do
      too_large = Client::HTTP.const_get(:MessageTooLargeError).new("Server response body exceeds 64 bytes")
      failing_polls(1) { Client::RequestHandlerError.new(too_large.message, {}, error_type: :internal_error, original_error: too_large) }
      @client.stubs(:wait_for_next_events_poll).never

      error = assert_raises(Client::RequestHandlerError) { @client.watch_events(name: "deploy.finished", cursor: "0") { |_batch| flunk } }

      assert_match(/exceeds 64 bytes/, error.message)
    end

    test "watch_events stops when its cancellation is cancelled" do
      cancellation = Cancellation.new(request_id: "watch")
      @client.stubs(:wait_for_next_events_poll).with do |_seconds, _cancellation|
        cancellation.cancel(reason: "done")
        true
      end

      @client.watch_events(name: "deploy.finished", cursor: "5", cancellation: cancellation) { |_batch| flunk("nothing moved") }

      assert_equal 1, @polls.size
    end

    test "watch_events returns when its cancellation is cancelled while a poll is in flight" do
      cancellation = Cancellation.new(request_id: "watch")
      server = Server.new(name: "cancelling_server")
      server.define_event(name: "deploy.finished", description: "A deploy finished", authorize: proc { true }) do |_arguments, cursor, max_events:|
        cancellation.cancel(reason: "done")
        Events::Batch.new(cursor: cursor)
      end
      client = client_for(server)
      client.connect(mode: :modern)

      assert_nil client.watch_events(name: "deploy.finished", cursor: "0", cancellation: cancellation) { |_batch| flunk("nothing moved") }
    end

    test "watch_events raises a cancellation that is not its own" do
      @client.stubs(:poll_events).raises(CancelledError.new(request_id: "other"))

      assert_raises(CancelledError) do
        @client.watch_events(name: "deploy.finished", cursor: "0", cancellation: Cancellation.new(request_id: "watch")) { |_batch| flunk }
      end
      assert_raises(CancelledError) { @client.watch_events(name: "deploy.finished", cursor: "0") { |_batch| flunk } }
    end

    test "a cancellation ends the wait between two polls" do
      cancellation = Cancellation.new(request_id: "watch")
      canceller = Thread.new do
        sleep(0.05)
        cancellation.cancel(reason: "done")
      end
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      @client.send(:wait_for_next_events_poll, 30, cancellation)
      @client.send(:wait_for_next_events_poll, 30, cancellation)

      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    ensure
      canceller&.join
    end

    test "a wait that wakes early goes on until its time is up" do
      # Never cancelled, and it hands the hook it is given to the test, which fires it without a cancellation:
      # that wakes the waiter as a spurious wakeup would.
      never_cancelled = Class.new do
        attr_reader :hooks, :removed

        def initialize
          @hooks = Queue.new
        end

        def on_cancel(&block)
          hooks << block
          block
        end

        def off_cancel(hook)
          @removed = hook
        end

        def cancelled?
          false
        end
      end.new
      woken_at = nil
      waker = Thread.new do
        hook = never_cancelled.hooks.pop
        next unless hook

        # Several wakes well inside the 0.3 seconds asked for, since one that comes before the waiter waits is lost.
        5.times do
          sleep(0.02)
          hook.call(nil)
          woken_at ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      @client.send(:wait_for_next_events_poll, 0.3, never_cancelled)
      finished = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      never_cancelled.hooks << nil
      waker.join

      assert_operator finished - started, :>=, 0.3
      assert_operator woken_at, :<, finished
      refute_nil never_cancelled.removed
    ensure
      never_cancelled.hooks << nil
      waker&.join
    end

    test "a poll refused for its headers again after the event types were listed is not sent a third time" do
      methods = []
      @client.stubs(:request).with do |method:, **|
        methods << method
        method == Methods::EVENTS_POLL
      end.raises(Client::ServerError.new("Header mismatch", code: ErrorCodes::HEADER_MISMATCH))
      @client.stubs(:request).with { |method:, **| method == Methods::EVENTS_LIST }.returns({ "result" => { "events" => [] } })

      error = assert_raises(Client::ServerError) { @client.poll_events(name: "deploy.finished") }

      assert_equal ErrorCodes::HEADER_MISMATCH, error.code
      assert_equal 2, methods.count(Methods::EVENTS_POLL)
    end

    test "a result that is not one of the method is refused" do
      [
        { "events" => "x" },
        { "events" => [1] },
        { "events" => [{ "name" => "n" }] },
        { "events" => [{ "eventId" => 1 }] },
        { "events" => [], "cursor" => 5 },
        { "events" => [], "cursor" => "c\xFF".dup.force_encoding(Encoding::UTF_8) },
        { "events" => [{ "eventId" => "e\xFF".dup.force_encoding(Encoding::UTF_8) }], "cursor" => "c" },
        nil,
      ].each do |result|
        @client.stubs(:request).returns({ "result" => result })

        assert_raises(Client::EventsResultError, result.inspect) { @client.poll_events(name: "deploy.finished") }
      end
      [
        { "events" => {} },
        { "events" => [], "nextCursor" => 5 },
        { "events" => [], "nextCursor" => false },
        { "events" => [], "nextCursor" => "p\xFF".dup.force_encoding(Encoding::UTF_8) },
      ].each do |result|
        @client.stubs(:request).returns({ "result" => result })

        assert_raises(Client::EventsResultError, result.inspect) { @client.list_events }
      end
      @client.stubs(:request).returns({ "result" => { "events" => [], "nextCursor" => "page-2" } })

      assert_equal "page-2", @client.list_events.next_cursor
    end

    test "a response of the transport that is not a Hash is refused" do
      answering = Struct.new(:result).new({ "events" => [], "cursor" => "c" })
      [nil, true, 5, "accepted", [{ "result" => { "events" => [] } }], answering].each do |response|
        @client.transport.stubs(:send_request).returns(response)

        error = assert_raises(Client::EventsResultError, response.inspect) { @client.poll_events(name: "deploy.finished") }
        assert_equal "events/poll returned no response object.", error.message

        error = assert_raises(Client::EventsResultError, response.inspect) { @client.list_events }
        assert_equal "events/list returned no response object.", error.message
      end
    end

    test "watch_events raises when the server answers a poll without a message" do
      json = { "content-type" => "application/json" }
      [[202, {}, ""], [200, json, ""], [200, json, "null"]].each do |answer|
        polls = 0
        stubs = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post("/") do |env|
            message = JSON.parse(env.request_body)
            if message["method"] == Methods::EVENTS_POLL
              polls += 1
              answer
            else
              discovered = {
                supportedVersions: [Configuration::LATEST_MODERN_PROTOCOL_VERSION],
                capabilities: { extensions: Events.capability },
                resultType: "complete",
              }
              [200, json, { jsonrpc: "2.0", id: message["id"], result: discovered }.to_json]
            end
          end
        end
        client = Client.new(transport: Client::HTTP.new(url: "http://example.com") { |faraday| faraday.adapter(:test, stubs) })
        client.connect(mode: :modern)
        client.stubs(:wait_for_next_events_poll).never

        error = assert_raises(Client::EventsResultError, answer.inspect) do
          client.watch_events(name: "deploy.finished") { |_batch| flunk }
        end

        assert_equal "events/poll returned no response object.", error.message
        assert_equal 1, polls
      end
    end

    test "watch_events raises once the process of a stdio server has ended" do
      script = Tempfile.new(["events_server", ".rb"])
      script.write(<<~RUBY)
        require "mcp"

        server = MCP::Server.new(name: "gone", events: [])
        server.define_event(name: "tick", description: "tick", authorize: proc { |_arguments, server_context:| true }) do |_arguments, cursor, **|
          MCP::Events::Batch.new(cursor: cursor || "0")
        end
        $stdout.sync = true
        puts server.handle_json($stdin.gets)
        sleep
      RUBY
      script.close
      transport = Client::Stdio.new(
        command: RbConfig.ruby,
        args: ["-I", File.expand_path("../../lib", __dir__), script.path],
        inherit_env: true,
        read_timeout: 30,
      )
      client = Client.new(transport: transport)
      client.connect(mode: :modern, capabilities: { extensions: Events.capability })
      process = transport.instance_variable_get(:@wait_thread)
      Process.kill("KILL", process.pid)
      assert process.join(10), "the server process did not end"

      error = Timeout.timeout(10) do
        assert_raises(Client::RequestHandlerError) { client.watch_events(name: "tick") { |_batch| flunk } }
      end

      assert_equal "Server process has exited", error.message
    ensure
      transport.close
      script.unlink
    end

    test "watch_events raises once a stdio server that is still running has closed its output" do
      script = Tempfile.new(["events_server", ".rb"])
      script.write(<<~RUBY)
        require "mcp"

        server = MCP::Server.new(name: "mute", events: [])
        server.define_event(name: "tick", description: "tick", authorize: proc { |_arguments, server_context:| true }) do |_arguments, cursor, **|
          MCP::Events::Batch.new(cursor: cursor || "0")
        end
        $stdout.sync = true
        puts server.handle_json($stdin.gets)
        # `$stdout.close` would leave descriptor 1, and so the pipe, open.
        $stdout.reopen(IO::NULL, "w")
        sleep
      RUBY
      script.close
      transport = Client::Stdio.new(
        command: RbConfig.ruby,
        args: ["-I", File.expand_path("../../lib", __dir__), script.path],
        inherit_env: true,
        read_timeout: 30,
      )
      client = Client.new(transport: transport)
      client.connect(mode: :modern, capabilities: { extensions: Events.capability })

      error = Timeout.timeout(10) do
        assert_raises(Client::RequestHandlerError) { client.watch_events(name: "tick") { |_batch| flunk } }
      end

      assert_equal "Server process closed stdout unexpectedly", error.message
      assert_predicate transport.instance_variable_get(:@wait_thread), :alive?
    ensure
      transport.close
      script.unlink
    end

    test "watch_events raises once a stdio server that is still running has closed its input" do
      script = Tempfile.new(["events_server", ".rb"])
      script.write(<<~RUBY)
        require "mcp"

        server = MCP::Server.new(name: "deaf", events: [])
        server.define_event(name: "tick", description: "tick", authorize: proc { |_arguments, server_context:| true }) do |_arguments, cursor, **|
          MCP::Events::Batch.new(cursor: cursor || "0")
        end
        $stdout.sync = true
        request = $stdin.gets
        $stdin.reopen(IO::NULL)
        puts server.handle_json(request)
        sleep
      RUBY
      script.close
      transport = Client::Stdio.new(
        command: RbConfig.ruby,
        args: ["-I", File.expand_path("../../lib", __dir__), script.path],
        inherit_env: true,
        read_timeout: 30,
      )
      client = Client.new(transport: transport)
      client.connect(mode: :modern, capabilities: { extensions: Events.capability })
      client.expects(:wait_for_next_events_poll).never

      error = Timeout.timeout(10) do
        assert_raises(Client::RequestHandlerError) { client.watch_events(name: "tick") { |_batch| flunk } }
      end

      assert_equal "Failed to write to server process", error.message
      assert_instance_of Errno::EPIPE, error.original_error
      assert_predicate transport.instance_variable_get(:@wait_thread), :alive?
      refute_predicate transport, :server_output_ended?
      assert_predicate transport, :server_input_ended?

      transport.close
      client.connect(mode: :modern, capabilities: { extensions: Events.capability })

      refute_predicate transport, :server_input_ended?
    ensure
      transport.close
      script.unlink
    end

    test "watch_events raises the failure of a poll that left the transport closed, without waiting" do
      lost = Client::RequestHandlerError.new("connection lost", {}, error_type: :internal_error)
      failing_polls(1) do
        @client.transport.close
        lost
      end
      @client.stubs(:wait_for_next_events_poll).never

      error = assert_raises(Client::RequestHandlerError) { @client.watch_events(name: "deploy.finished", cursor: "0") { |_batch| flunk } }

      assert_same lost, error
      assert_nil @client.events_capability
    end

    test "watch_events raises the failure of the list it asks for again when that left the transport closed, without waiting" do
      lost = Client::RequestHandlerError.new("connection lost", {}, error_type: :internal_error)
      failing_polls(1) { Client::ServerError.new("Event type not found", code: Events::ErrorCodes::NOT_FOUND) }
      failing_requests("events/list", 1) do
        @client.transport.close
        lost
      end
      @client.stubs(:wait_for_next_events_poll).never

      error = assert_raises(Client::RequestHandlerError) { @client.watch_events(name: "deploy.finished", cursor: "0") { |_batch| flunk } }

      assert_same lost, error
      assert_nil @client.events_capability
    end

    test "watch_events returns when it is cancelled, although the failed poll left the transport closed" do
      cancellation = Cancellation.new(request_id: "watch")
      lost = Client::RequestHandlerError.new("connection lost", {}, error_type: :internal_error)
      @client.stubs(:poll_events).with do |**|
        @client.transport.close
        cancellation.cancel(reason: "done")
        true
      end.raises(lost)
      @client.stubs(:wait_for_next_events_poll).never

      assert_nil(@client.watch_events(name: "deploy.finished", cursor: "0", cancellation: cancellation) { |_batch| flunk })
      assert_nil @client.events_capability
    end

    test "watch_events says that the client is not connected when its transport is closed between two polls" do
      waits = 0
      @client.stubs(:wait_for_next_events_poll).with do |_seconds, _cancellation|
        waits += 1
        @client.transport.close
        true
      end

      error = assert_raises(Client::EventsNotAdvertisedError) { @client.watch_events(name: "deploy.finished", cursor: "5") { |_batch| flunk("nothing moved") } }

      assert_match(/\AThe client is not connected;/, error.message)
      assert_equal 1, waits
      assert_equal 1, @polls.size
    end

    test "watch_events raises once a stdio server has sent a frame over the limit, which closes the transport" do
      script = Tempfile.new(["events_server", ".rb"])
      script.write(<<~RUBY)
        require "mcp"

        server = MCP::Server.new(name: "loud", events: [])
        server.define_event(name: "tick", description: "tick", authorize: proc { |_arguments, server_context:| true }) do |_arguments, cursor, **|
          MCP::Events::Batch.new(cursor: cursor || "0")
        end
        $stdout.sync = true
        puts server.handle_json($stdin.gets)
        $stdin.gets
        puts "x" * 40_000
        $stdin.read
      RUBY
      script.close
      transport = Client::Stdio.new(
        command: RbConfig.ruby,
        args: ["-I", File.expand_path("../../lib", __dir__), script.path],
        inherit_env: true,
        read_timeout: 30,
        max_line_bytes: 16_384,
      )
      client = Client.new(transport: transport)
      client.connect(mode: :modern, capabilities: { extensions: Events.capability })
      client.stubs(:wait_for_next_events_poll).never

      error = Timeout.timeout(10) do
        assert_raises(Client::RequestHandlerError) { client.watch_events(name: "tick") { |_batch| flunk } }
      end

      assert_equal "Server response frame exceeds 16384 bytes without a newline", error.message
      refute_predicate transport, :connected?
    ensure
      transport.close
      script.unlink
    end

    test "watch_events needs a block and sane intervals" do
      assert_raises(ArgumentError) { @client.watch_events(name: "deploy.finished") }
      assert_raises(ArgumentError) { @client.watch_events(name: "deploy.finished", poll_interval_floor: -1) { |_batch| nil } }
      assert_raises(ArgumentError) { @client.watch_events(name: "deploy.finished", poll_interval_floor: 5, max_poll_interval: 1) { |_batch| nil } }
      assert_raises(ArgumentError) { @client.watch_events(name: "deploy.finished", poll_interval_floor: 0) { |_batch| nil } }
      assert_raises(ArgumentError) { @client.watch_events(name: "deploy.finished", max_poll_interval: Float::INFINITY) { |_batch| nil } }
      assert_raises(ArgumentError) do
        @client.watch_events(name: "deploy.finished", poll_interval_floor: Float::INFINITY, max_poll_interval: Float::INFINITY) { |_batch| nil }
      end
    end

    private

    # Makes the next `count` polls fail with what the block returns, before they reach the server.
    def failing_polls(count, &error)
      failing_requests("events/poll", count, &error)
    end

    def failing_requests(method, count, &error)
      transport = @client.transport
      original = transport.method(:send_request)
      transport.define_singleton_method(:send_request) do |request:|
        if request[:method] == method && count.positive?
          count -= 1
          raise error.call
        end
        original.call(request: request)
      end
    end

    # An `MCP::Client` on the HTTP transport whose requests are served, in process, by `server` behind its own
    # Streamable HTTP transport. Each request is recorded in `@requests` with its method and headers.
    def client_for(server)
      server_transport = Server::Transports::StreamableHTTPTransport.new(server, listen_keepalive_interval: nil)
      @server_transports << server_transport
      requests = @requests
      stubs = Faraday::Adapter::Test::Stubs.new do |stub|
        stub.post("/") do |env|
          requests << { method: JSON.parse(env.request_body)["method"], headers: env.request_headers.to_h }
          rack_env = { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/", "rack.input" => StringIO.new(env.request_body) }
          env.request_headers.each do |name, value|
            key = name.upcase.tr("-", "_")
            rack_env[key == "CONTENT_TYPE" ? key : "HTTP_#{key}"] = value
          end
          status, headers, body = server_transport.handle_request(Rack::Request.new(rack_env))

          [status, headers, body.join]
        end
      end

      Client.new(transport: Client::HTTP.new(url: "http://example.com") { |faraday| faraday.adapter(:test, stubs) })
    end
  end
end
