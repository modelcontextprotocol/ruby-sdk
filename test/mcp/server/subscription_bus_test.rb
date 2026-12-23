# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    class SubscriptionBusTest < ActiveSupport::TestCase
      test "publish delivers the event to every registered listener" do
        bus = SubscriptionBus.new
        received = []
        bus.subscribe { |event| received << [:first, event] }
        bus.subscribe { |event| received << [:second, event] }

        event = Subscriptions::ToolsListChanged.new
        bus.publish(event)

        assert_equal [[:first, event], [:second, event]], received
      end

      test "the callable returned by subscribe unregisters the listener and is idempotent" do
        bus = SubscriptionBus.new
        received = []
        unsubscribe = bus.subscribe { |event| received << event }

        unsubscribe.call
        unsubscribe.call
        bus.publish(Subscriptions::ToolsListChanged.new)

        assert_empty received
      end

      test "subscribe requires a block" do
        assert_raises(ArgumentError) { SubscriptionBus.new.subscribe }
      end

      test "a raising exception reporter does not interrupt the remaining listeners" do
        bus = SubscriptionBus.new
        received = []
        bus.subscribe { raise "listener failed" }
        bus.subscribe { |event| received << event }
        event = Subscriptions::ToolsListChanged.new

        reporter = mock
        reporter.expects(:call).with(is_a(RuntimeError), { error: "SubscriptionBus listener failed" })
          .raises("reporter failed")
        MCP.configuration.stubs(:exception_reporter).returns(reporter)

        assert_nil bus.publish(event)
        assert_equal [event], received
      end

      test "a raising listener is reported through the given exception reporter" do
        global = []
        MCP.configuration.stubs(:exception_reporter).returns(->(error, _context) { global << error })
        reported = []
        bus = SubscriptionBus.new(exception_reporter: ->(error, context) { reported << [error.message, context] })
        received = []
        bus.subscribe { raise "listener boom" }
        bus.subscribe { |event| received << event }
        event = Subscriptions::ToolsListChanged.new

        bus.publish(event)

        assert_equal [["listener boom", { error: "SubscriptionBus listener failed" }]], reported
        assert_empty global
        assert_equal [event], received
      end

      test "the bus a transport builds for itself reports through the configuration of its server" do
        global = []
        MCP.configuration.stubs(:exception_reporter).returns(->(error, _context) { global << error })
        reported = []
        server = Server.new(name: "bus_test", configuration: MCP::Configuration.new)
        transport = Transports::StreamableHTTPTransport.new(server)
        # Assigned after the transport is built: the bus looks the reporter up on each report.
        server.configuration.exception_reporter = ->(error, _context) { reported << error.message }
        bus = transport.instance_variable_get(:@subscription_bus)
        bus.subscribe { raise "listener boom" }

        bus.publish(Subscriptions::ToolsListChanged.new)

        assert_equal ["listener boom"], reported
        assert_empty global
      ensure
        transport&.close
      end

      test "a raising listener is reported and does not stop delivery to the remaining listeners" do
        bus = SubscriptionBus.new
        received = []
        bus.subscribe { raise "listener boom" }
        bus.subscribe { |event| received << event }

        reported = []
        original_reporter = MCP.configuration.exception_reporter
        MCP.configuration.exception_reporter = ->(error, context) { reported << [error, context] }
        begin
          event = Subscriptions::PromptsListChanged.new
          bus.publish(event)
        ensure
          MCP.configuration.exception_reporter = original_reporter
        end

        assert_equal [event], received
        assert_equal 1, reported.size
        assert_equal "listener boom", reported[0][0].message
      end
    end
  end
end
