# frozen_string_literal: true

require "test_helper"

module MCP
  class Tool
    class ResponseTest < ActiveSupport::TestCase
      test "#initialize with content" do
        content = [{
          type: "text",
          text: "Unauthorized",
        }]
        response = Response.new(content)

        assert_equal content, response.content
        refute response.error?
      end

      test "#content_provided? distinguishes empty content from omitted or nil content" do
        assert Response.new([]).content_provided?
        refute Response.new.content_provided?
        refute Response.new(nil).content_provided?
      end

      test "#initialize with content and error set to true" do
        content = [{
          type: "text",
          text: "Unauthorized",
        }]
        response = Response.new(content, error: true)

        assert_equal content, response.content
        assert response.error?
      end

      test "#initialize with content and error explicitly set to false" do
        content = [{
          type: "text",
          text: "Unauthorized",
        }]
        response = Response.new(content, error: false)

        assert_equal content, response.content
        refute response.error?
      end

      test "#initialize with content and structuredContent" do
        content = [{
          type: "text",
          text: "{\"code\":401,\"message\":\"Unauthorized\"}",
        }]
        structured_content = { code: 401, message: "Unauthorized" }
        response = Response.new(content, structured_content: structured_content)

        assert_equal content, response.content
        assert_equal structured_content, response.structured_content
        refute response.error?
      end

      test "#error? for a standard response" do
        response = Response.new(nil, error: false)
        refute response.error?
      end

      test "#error? for an error response" do
        response = Response.new(nil, error: true)
        assert response.error?
      end

      test "#to_h for a standard response" do
        content = [{
          type: "text",
          text: "Unauthorized",
        }]
        response = Response.new(content)
        actual = response.to_h

        assert_equal [:content, :isError], actual.keys
        assert_equal content, actual[:content]
        refute actual[:isError]
      end

      test "#to_h for an error response" do
        content = [{
          type: "text",
          text: "Unauthorized",
        }]
        response = Response.new(content, error: true)
        actual = response.to_h
        assert_equal [:content, :isError], actual.keys
        assert_equal content, actual[:content]
        assert actual[:isError]
      end

      test "#to_h serializes MCP::Content objects and keeps hashes as they are" do
        link = Resource.new(uri: "file:///a.txt", name: "a.txt")
        embedded = Resource::TextContents.new(uri: "file:///b.txt", mime_type: "text/plain", text: "b")
        hash = { type: "text", text: "hash" }
        content = [
          Content::Text.new("object"),
          Content::Image.new("aW1n", "image/png"),
          Content::Audio.new("YXVkaW8=", "audio/wav"),
          Content::ResourceLink.new(link),
          Content::EmbeddedResource.new(embedded),
          hash,
        ]

        assert_equal(
          [
            { type: "text", text: "object" },
            { type: "image", data: "aW1n", mimeType: "image/png" },
            { type: "audio", data: "YXVkaW8=", mimeType: "audio/wav" },
            { type: "resource_link", uri: "file:///a.txt", name: "a.txt" },
            { type: "resource", resource: { uri: "file:///b.txt", mimeType: "text/plain", text: "b" } },
            hash,
          ],
          Response.new(content).to_h[:content],
        )
      end

      test "#to_h for a standard response with content and structured content" do
        content = [{
          type: "text",
          text: "{\"code\":401,\"message\":\"Unauthorized\"}",
        }]
        structured_content = { code: 401, message: "Unauthorized" }
        response = Response.new(content, structured_content: structured_content)
        actual = response.to_h

        assert_equal [:content, :isError, :structuredContent], actual.keys
        assert_equal content, actual[:content]
        assert_equal structured_content, actual[:structuredContent]
        refute actual[:isError]
      end

      test "#to_h for a standard response with nil content and structured content" do
        structured_content = { code: 401, message: "Unauthorized" }
        response = Response.new(nil, structured_content: structured_content)
        actual = response.to_h

        assert_equal [:content, :isError, :structuredContent], actual.keys
        assert_equal([], actual[:content])
        assert_equal structured_content, actual[:structuredContent]
        refute actual[:isError]
      end

      test "#to_h for a standard response with structured content only" do
        structured_content = { code: 401, message: "Unauthorized" }
        response = Response.new(structured_content: structured_content)
        actual = response.to_h

        assert_equal [:content, :isError, :structuredContent], actual.keys
        assert_equal([], actual[:content])
        assert_equal structured_content, actual[:structuredContent]
        refute actual[:isError]
      end

      test "#to_h includes _meta when present" do
        meta = { "application/vnd.ant.mcp-app" => { "csp" => "default-src 'self'" } }
        response = Response.new([{ type: "text", text: "ok" }], meta: meta)
        actual = response.to_h

        assert_equal meta, actual[:_meta]
      end

      test "#to_h distinguishes explicit null structured content from an omitted keyword" do
        omitted = Response.new
        explicit = Response.new(structured_content: nil)

        assert_nil omitted.structured_content
        assert_nil explicit.structured_content
        refute omitted.to_h.key?(:structuredContent)
        assert explicit.to_h.key?(:structuredContent)
        assert_nil explicit.to_h.fetch(:structuredContent)
      end

      test "#to_h omits _meta when nil" do
        response = Response.new([{ type: "text", text: "ok" }])

        refute response.to_h.key?(:_meta)
      end
    end
  end
end
