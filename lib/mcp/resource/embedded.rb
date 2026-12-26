# frozen_string_literal: true

module MCP
  class Resource
    class Embedded
      attr_reader :resource, :annotations

      def initialize(resource:, annotations: nil)
        @resource = resource
        @annotations = Annotations.from(annotations)
      end

      def to_h
        { resource: resource.to_h, annotations: annotations&.to_h }.compact
      end
    end
  end
end
