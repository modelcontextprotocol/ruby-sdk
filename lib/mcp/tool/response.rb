# frozen_string_literal: true

require_relative "../content"

module MCP
  class Tool
    class Response
      NOT_GIVEN = Object.new.freeze

      attr_reader :content, :structured_content, :meta

      def initialize(content = NOT_GIVEN, deprecated_error = NOT_GIVEN, error: false, structured_content: NOT_GIVEN, meta: nil)
        if deprecated_error != NOT_GIVEN
          warn("Passing `error` with the 2nd argument of `Response.new` is deprecated. Use keyword argument like `Response.new(content, error: error)` instead.", uplevel: 1)
          error = deprecated_error
        end

        content_given = !content.equal?(NOT_GIVEN)
        @content_provided = content_given && !content.nil?
        @content = content_given ? (content || []) : []
        @error = error
        @structured_content_provided = !structured_content.equal?(NOT_GIVEN)
        @structured_content = @structured_content_provided ? structured_content : nil
        @meta = meta
      end

      def content_provided?
        @content_provided
      end

      def error?
        !!@error
      end

      def to_h
        result = { content: serialized_content, isError: error? }
        result[:structuredContent] = @structured_content if @structured_content_provided
        result[:_meta] = meta unless meta.nil?
        result
      end

      private

      # JSON cannot generate an `MCP::Content` object, so each one is written as the content block it stands for.
      # Any other item is already in its wire form and is kept as it is.
      def serialized_content
        return content unless content.is_a?(Array)

        content.map do |item|
          case item
          when Content::Text, Content::Image, Content::Audio, Content::ResourceLink, Content::EmbeddedResource
            item.to_h
          else
            item
          end
        end
      end
    end
  end
end
