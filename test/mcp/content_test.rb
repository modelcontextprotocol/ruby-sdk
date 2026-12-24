# frozen_string_literal: true

require "test_helper"

module MCP
  module Content
    class ImageTest < ActiveSupport::TestCase
      test "#to_h returns mimeType (camelCase) per MCP spec" do
        image = Image.new("base64data", "image/png")
        result = image.to_h

        assert_equal "image/png", result[:mimeType]
        refute result.key?(:mime_type), "Expected camelCase mimeType, got snake_case mime_type"
        assert_equal "image", result[:type]
        assert_equal "base64data", result[:data]
      end

      test "#to_h with annotations" do
        image = Image.new("base64data", "image/png", annotations: { audience: ["user"] })
        result = image.to_h

        assert_equal({ audience: ["user"] }, result[:annotations])
      end

      test "#to_h serializes annotations given as MCP::Annotations" do
        annotations = Annotations.new(audience: ["user"], priority: 0.5, last_modified: "2025-01-12T15:00:58Z")
        image = Image.new("base64data", "image/png", annotations: annotations)

        assert_equal(
          { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" },
          image.to_h[:annotations],
        )
      end

      test "annotations given as a Hash are serialized as an Annotations instance is" do
        expected = { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" }

        [{ last_modified: "2025-01-12T15:00:58Z" }, { lastModified: "2025-01-12T15:00:58Z" }].each do |last_modified|
          image = Image.new("base64data", "image/png", annotations: { audience: ["user"], priority: 0.5 }.merge(last_modified))

          assert_kind_of Annotations, image.annotations
          assert_equal expected, image.to_h[:annotations]
        end
      end

      test "annotations given as a Hash are validated" do
        error = assert_raises(ArgumentError) do
          Image.new("base64data", "image/png", annotations: { priority: 2 })
        end

        assert_equal "The value of priority must be between 0 and 1.", error.message
      end

      test "#to_h without annotations omits the key" do
        image = Image.new("base64data", "image/png")
        result = image.to_h

        refute result.key?(:annotations)
      end

      test "#to_h with meta" do
        meta = { "application/vnd.ant.mcp-app" => { "csp" => "default-src 'self'" } }
        image = Image.new("base64data", "image/png", meta: meta)

        assert_equal meta, image.to_h[:_meta]
      end

      test "#to_h without meta omits the key" do
        image = Image.new("base64data", "image/png")

        refute image.to_h.key?(:_meta)
      end
    end

    class AudioTest < ActiveSupport::TestCase
      test "#to_h returns correct format per MCP spec" do
        audio = Audio.new("base64data", "audio/wav")
        result = audio.to_h

        assert_equal "audio", result[:type]
        assert_equal "base64data", result[:data]
        assert_equal "audio/wav", result[:mimeType]
      end

      test "#to_h with annotations" do
        audio = Audio.new("base64data", "audio/wav", annotations: { audience: ["user"] })
        result = audio.to_h

        assert_equal({ audience: ["user"] }, result[:annotations])
      end

      test "#to_h serializes annotations given as MCP::Annotations" do
        annotations = Annotations.new(audience: ["user"], priority: 0.5, last_modified: "2025-01-12T15:00:58Z")
        audio = Audio.new("base64data", "audio/wav", annotations: annotations)

        assert_equal(
          { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" },
          audio.to_h[:annotations],
        )
      end

      test "annotations given as a Hash are serialized as an Annotations instance is" do
        expected = { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" }

        [{ last_modified: "2025-01-12T15:00:58Z" }, { lastModified: "2025-01-12T15:00:58Z" }].each do |last_modified|
          audio = Audio.new("base64data", "audio/wav", annotations: { audience: ["user"], priority: 0.5 }.merge(last_modified))

          assert_kind_of Annotations, audio.annotations
          assert_equal expected, audio.to_h[:annotations]
        end
      end

      test "annotations given as a Hash are validated" do
        error = assert_raises(ArgumentError) do
          Audio.new("base64data", "audio/wav", annotations: { priority: 2 })
        end

        assert_equal "The value of priority must be between 0 and 1.", error.message
      end

      test "#to_h without annotations omits the key" do
        audio = Audio.new("base64data", "audio/wav")
        result = audio.to_h

        refute result.key?(:annotations)
      end

      test "#to_h with meta" do
        meta = { "application/vnd.ant.mcp-app" => { "csp" => "default-src 'self'" } }
        audio = Audio.new("base64data", "audio/wav", meta: meta)

        assert_equal meta, audio.to_h[:_meta]
      end

      test "#to_h without meta omits the key" do
        audio = Audio.new("base64data", "audio/wav")

        refute audio.to_h.key?(:_meta)
      end
    end

    class EmbeddedResourceTest < ActiveSupport::TestCase
      test "#to_h returns correct format per MCP spec" do
        resource = Object.new
        def resource.to_h
          { uri: "test://example", mimeType: "text/plain", text: "content" }
        end

        embedded = EmbeddedResource.new(resource)
        result = embedded.to_h

        assert_equal "resource", result[:type]
        assert_equal({ uri: "test://example", mimeType: "text/plain", text: "content" }, result[:resource])
      end

      test "#to_h with annotations" do
        resource = Object.new
        def resource.to_h
          { uri: "test://x" }
        end

        embedded = EmbeddedResource.new(resource, annotations: { audience: ["user"] })
        result = embedded.to_h

        assert_equal({ audience: ["user"] }, result[:annotations])
      end

      test "#to_h serializes annotations given as MCP::Annotations" do
        resource = Object.new
        def resource.to_h
          { uri: "test://x" }
        end

        annotations = Annotations.new(audience: ["user"], priority: 0.5, last_modified: "2025-01-12T15:00:58Z")
        embedded = EmbeddedResource.new(resource, annotations: annotations)

        assert_equal(
          { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" },
          embedded.to_h[:annotations],
        )
      end

      test "annotations given as a Hash are serialized as an Annotations instance is" do
        resource = Object.new
        def resource.to_h
          { uri: "test://x" }
        end

        expected = { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" }

        [{ last_modified: "2025-01-12T15:00:58Z" }, { lastModified: "2025-01-12T15:00:58Z" }].each do |last_modified|
          embedded = EmbeddedResource.new(resource, annotations: { audience: ["user"], priority: 0.5 }.merge(last_modified))

          assert_kind_of Annotations, embedded.annotations
          assert_equal expected, embedded.to_h[:annotations]
        end
      end

      test "annotations given as a Hash are validated" do
        resource = Object.new
        def resource.to_h
          { uri: "test://x" }
        end

        error = assert_raises(ArgumentError) do
          EmbeddedResource.new(resource, annotations: { priority: 2 })
        end

        assert_equal "The value of priority must be between 0 and 1.", error.message
      end

      test "#to_h without annotations omits the key" do
        resource = Object.new
        def resource.to_h
          { uri: "test://x" }
        end

        embedded = EmbeddedResource.new(resource)
        result = embedded.to_h

        refute result.key?(:annotations)
      end

      test "#to_h with meta" do
        resource = Object.new
        def resource.to_h
          { uri: "test://x" }
        end

        meta = { "application/vnd.ant.mcp-app" => { "csp" => "default-src 'self'" } }
        embedded = EmbeddedResource.new(resource, meta: meta)

        assert_equal meta, embedded.to_h[:_meta]
      end

      test "#to_h without meta omits the key" do
        resource = Object.new
        def resource.to_h
          { uri: "test://x" }
        end

        embedded = EmbeddedResource.new(resource)

        refute embedded.to_h.key?(:_meta)
      end
    end

    class ResourceLinkTest < ActiveSupport::TestCase
      test "#to_h returns correct format per MCP spec" do
        resource = Resource.new(
          uri: "file:///project/src/main.rs",
          name: "main.rs",
          description: "Primary application entry point",
          mime_type: "text/x-rust",
        )

        result = ResourceLink.new(resource).to_h

        assert_equal(
          {
            uri: "file:///project/src/main.rs",
            name: "main.rs",
            description: "Primary application entry point",
            mimeType: "text/x-rust",
            type: "resource_link",
          },
          result,
        )
      end

      test "#to_h carries the optional fields of the resource" do
        resource = Resource.new(
          uri: "file:///project/src/main.rs",
          name: "main.rs",
          title: "Main",
          icons: [Icon.new(mime_type: "image/png", sizes: ["48x48"], src: "https://example.com/icon.png", theme: "light")],
          annotations: Annotations.new(audience: ["user"], priority: 0.5, last_modified: "2025-01-12T15:00:58Z"),
          size: 0,
          meta: { "example" => "value" },
        )

        result = ResourceLink.new(resource).to_h

        assert_equal(
          {
            uri: "file:///project/src/main.rs",
            name: "main.rs",
            title: "Main",
            icons: [{ mimeType: "image/png", sizes: ["48x48"], src: "https://example.com/icon.png", theme: "light" }],
            annotations: { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" },
            size: 0,
            _meta: { "example" => "value" },
            type: "resource_link",
          },
          result,
        )
      end

      test "#to_h with a class-based resource" do
        resource_class = Class.new(Resource) do
          uri "file:///docs/user_guide.md"
          resource_name "user_guide"
          mime_type "text/markdown"
        end

        result = ResourceLink.new(resource_class).to_h

        assert_equal(
          { uri: "file:///docs/user_guide.md", name: "user_guide", mimeType: "text/markdown", type: "resource_link" },
          result,
        )
      end
    end

    class TextTest < ActiveSupport::TestCase
      test "#to_h returns correct format per MCP spec" do
        text = Text.new("hello")
        result = text.to_h

        assert_equal "text", result[:type]
        assert_equal "hello", result[:text]
      end

      test "#to_h with annotations" do
        text = Text.new("hello", annotations: { audience: ["user"] })

        assert_equal({ audience: ["user"] }, text.to_h[:annotations])
      end

      test "#to_h serializes annotations given as MCP::Annotations" do
        annotations = Annotations.new(audience: ["user"], priority: 0.5, last_modified: "2025-01-12T15:00:58Z")
        text = Text.new("hello", annotations: annotations)

        assert_equal(
          { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" },
          text.to_h[:annotations],
        )
      end

      test "annotations given as a Hash are serialized as an Annotations instance is" do
        expected = { audience: ["user"], priority: 0.5, lastModified: "2025-01-12T15:00:58Z" }

        [{ last_modified: "2025-01-12T15:00:58Z" }, { lastModified: "2025-01-12T15:00:58Z" }].each do |last_modified|
          text = Text.new("hello", annotations: { audience: ["user"], priority: 0.5 }.merge(last_modified))

          assert_kind_of Annotations, text.annotations
          assert_equal expected, text.to_h[:annotations]
        end
      end

      test "annotations given as a Hash are validated" do
        error = assert_raises(ArgumentError) do
          Text.new("hello", annotations: { priority: 2 })
        end

        assert_equal "The value of priority must be between 0 and 1.", error.message
      end

      test "#to_h without annotations omits the key" do
        text = Text.new("hello")

        refute text.to_h.key?(:annotations)
      end

      test "#to_h with meta" do
        meta = { "application/vnd.ant.mcp-app" => { "csp" => "default-src 'self'" } }
        text = Text.new("hello", meta: meta)

        assert_equal meta, text.to_h[:_meta]
      end

      test "#to_h without meta omits the key" do
        text = Text.new("hello")

        refute text.to_h.key?(:_meta)
      end
    end
  end
end
