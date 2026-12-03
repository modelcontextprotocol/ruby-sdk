# frozen_string_literal: true

require_relative "methods"

module MCP
  # The typed change-event vocabulary of `subscriptions/listen` (SEP-2575):
  # `MCP::Server::SubscriptionBus` carries these events between processes. Each event maps onto exactly one
  # change notification method; the wire shape itself never travels through these classes.
  module Subscriptions
    # Base for the payload-free list-changed events; equality is class identity.
    class ListChangedEvent
      def initialize
        freeze
      end

      def ==(other)
        other.instance_of?(self.class)
      end
      alias_method :eql?, :==

      def hash
        self.class.hash
      end
    end

    # Announces `notifications/tools/list_changed`.
    class ToolsListChanged < ListChangedEvent; end

    # Announces `notifications/prompts/list_changed`.
    class PromptsListChanged < ListChangedEvent; end

    # Announces `notifications/resources/list_changed`.
    class ResourcesListChanged < ListChangedEvent; end

    # Announces `notifications/resources/updated` for one resource URI.
    class ResourceUpdated
      attr_reader :uri

      def initialize(uri:)
        raise ArgumentError, "uri must be a String" unless uri.is_a?(String)

        @uri = -uri
        freeze
      end

      def ==(other)
        other.instance_of?(self.class) && other.uri == uri
      end
      alias_method :eql?, :==

      def hash
        [self.class, uri].hash
      end
    end

    class << self
      # Decodes a change notification into its typed event, or `nil` for any other method
      # (progress, log, and the other request- or session-scoped notifications).
      # Accepts symbol or string params keys, since parsed frames arrive in either form.
      def event_from_wire(method, params)
        case method
        when Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED
          ToolsListChanged.new
        when Methods::NOTIFICATIONS_PROMPTS_LIST_CHANGED
          PromptsListChanged.new
        when Methods::NOTIFICATIONS_RESOURCES_LIST_CHANGED
          ResourcesListChanged.new
        when Methods::NOTIFICATIONS_RESOURCES_UPDATED
          uri = params.is_a?(Hash) ? params[:uri] || params["uri"] : nil
          ResourceUpdated.new(uri: uri) if uri.is_a?(String)
        end
      end
    end
  end
end
