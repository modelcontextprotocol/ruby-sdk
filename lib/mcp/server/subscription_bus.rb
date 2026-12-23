# frozen_string_literal: true

require_relative "../subscriptions"

module MCP
  class Server
    # The change-event seam between notification publishers and open `subscriptions/listen` streams (SEP-2575).
    # `StreamableHTTPTransport` publishes a typed event for every tools/prompts/resources change and
    # delivers events arriving via `subscribe` to the matching streams it holds. This default bus is in-process:
    # `publish` invokes the registered listeners synchronously, so a single-process deployment behaves exactly as if
    # the transport wrote to its streams directly.
    #
    # In a multi-process deployment (such as Puma clustered mode), each worker holds only its own listen streams,
    # so a change published in one worker must reach the streams the other workers hold. Pass a bus backed by an external
    # pub/sub system (Redis, Postgres NOTIFY, and the like) via `StreamableHTTPTransport.new(server, subscription_bus: ...)`.
    # A custom bus implements the same two methods:
    #
    # - `publish(event)` delivers the event to the listeners registered in every process, including the publishing one.
    # - `subscribe { |event| ... }` registers a listener called once per arriving event and returns a callable that unregisters it.
    #
    # The bus carries the typed events of `MCP::Subscriptions` (`ToolsListChanged`, `PromptsListChanged`,
    # `ResourcesListChanged`, and `ResourceUpdated`), never JSON-RPC: subscription-id stamping and per-stream filter
    # matching stay in the transport, so a bus implementation can only move events between processes.
    # Listeners are synchronous and must not raise; the wire encoding an external backend uses between processes
    # is the implementation's own. The unregistering callable is idempotent (the transport calls it on `close`).
    # Listeners run outside the bus's own locks, on whichever thread receives the event, and one already selected for
    # delivery may still run after unregistering; the transport tolerates that through each stream's closed check.
    # `publish` runs on the notifier's thread, so a broker round trip belongs behind a timeout; a `publish` that raises
    # is reported by the transport without failing the notifier.
    #
    # `exception_reporter` receives what a listener raises; without one the global `MCP.configuration` reporter does.
    # The bus a transport builds for itself reports to the server of that transport. A bus shared by several servers
    # belongs to none of them, so pass the reporter it should use.
    class SubscriptionBus
      def initialize(exception_reporter: nil)
        @exception_reporter = exception_reporter
        @mutex = Mutex.new
        @listeners = {}
      end

      # Delivers the event synchronously to every registered listener. A raising listener is
      # reported through the configured exception reporter and does not stop delivery to the
      # remaining listeners.
      def publish(event)
        listeners = @mutex.synchronize { @listeners.values }
        listeners.each do |listener|
          listener.call(event)
        rescue => e
          report_listener_error(e)
        end
        nil
      end

      # Registers a listener for published events and returns a callable that unregisters it.
      def subscribe(&listener)
        raise ArgumentError, "subscribe requires a block" unless listener

        token = Object.new
        @mutex.synchronize { @listeners[token] = listener }

        proc do
          @mutex.synchronize { @listeners.delete(token) }
          nil
        end
      end

      private

      def report_listener_error(error)
        exception_reporter = @exception_reporter || MCP.configuration.exception_reporter
        exception_reporter.call(error, { error: "SubscriptionBus listener failed" })
      rescue StandardError
        nil
      end
    end
  end
end
