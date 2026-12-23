# frozen_string_literal: true

require "securerandom"
require_relative "core_ext/abstract_method_error"

module MCP
  class Transport
    # Initialize the transport with the server instance
    def initialize(server)
      @server = server
      server.transport = self
    end

    # Send a response to the client
    def send_response(response)
      raise AbstractMethodError, "Subclasses must implement send_response"
    end

    # Open the transport connection
    def open
      raise AbstractMethodError, "Subclasses must implement open"
    end

    # Close the transport connection
    def close
      raise AbstractMethodError, "Subclasses must implement close"
    end

    # Handle a JSON request
    # Returns a response that should be sent back to the client
    def handle_json_request(request)
      response = @server.handle_json(request)
      send_response(response) if response
    end

    # Handle an incoming request
    # Returns a response that should be sent back to the client
    def handle_request(request)
      response = @server.handle(request)
      send_response(response) if response
    end

    # Send a notification to the client.
    # Returns true if the notification was sent successfully.
    def send_notification(method, params = nil)
      raise AbstractMethodError, "Subclasses must implement send_notification"
    end

    # Send a JSON-RPC request to the client and wait for a response.
    def send_request(method, params = nil)
      raise AbstractMethodError, "Subclasses must implement send_request"
    end

    # Whether the transport serves the `subscriptions/listen` notification stream (MCP 2026-07-28, SEP-2575).
    # `Server#discover` strips the `listChanged`/`subscribe` capability flags when the transport cannot deliver
    # those notifications in the modern lifecycle.
    def serves_subscriptions_listen?
      false
    end

    # Whether the transport delivers notifications to a connected client outside the response to one of its
    # requests (`notifications/*/list_changed`, `notifications/resources/updated`). `Server#init` strips the
    # `listChanged`/`subscribe` capability flags when it does not, since the handshake would promise notifications
    # the transport drops.
    def delivers_notifications?
      true
    end

    private

    def generate_request_id
      SecureRandom.uuid
    end
  end
end
