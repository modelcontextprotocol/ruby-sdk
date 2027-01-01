# frozen_string_literal: true

require "test_helper"

module MCP
  class ResourceTemplateTest < ActiveSupport::TestCase
    test "#to_h does not have `:icons` key when icons is empty" do
      resource_template = ResourceTemplate.new(
        uri_template: "file:///{path}",
        name: "resource_template_without_icons",
        description: "a resource template without icons",
      )

      refute resource_template.to_h.key?(:icons)
    end

    test "#to_h does not have `:icons` key when icons is nil" do
      resource_template = ResourceTemplate.new(
        uri_template: "file:///{path}",
        name: "resource_template_without_icons",
        description: "a resource template without icons",
        icons: nil,
      )

      refute resource_template.to_h.key?(:icons)
    end

    test "#to_h includes icons when present" do
      resource_template = ResourceTemplate.new(
        uri_template: "file:///{path}",
        name: "resource_template_with_icons",
        description: "a resource template with icons",
        icons: [Icon.new(mime_type: "image/png", sizes: ["48x48"], src: "https://example.com", theme: "light")],
      )
      expected_icons = [{ mimeType: "image/png", sizes: ["48x48"], src: "https://example.com", theme: "light" }]

      assert_equal expected_icons, resource_template.to_h[:icons]
    end

    test "icons given as Hashes are converted through MCP::Icon" do
      resource_template = ResourceTemplate.new(
        uri_template: "file:///{path}",
        name: "resource_template_with_hash_icons",
        icons: [{ mime_type: "image/png", sizes: ["48x48"], src: "https://example.com" }],
      )

      assert_equal [{ mimeType: "image/png", sizes: ["48x48"], src: "https://example.com" }], resource_template.to_h[:icons]
    end

    test "icons given as Hashes are validated when the resource template is built" do
      exception = assert_raises(ArgumentError) do
        ResourceTemplate.new(
          uri_template: "file:///{path}",
          name: "resource_template_with_invalid_icons",
          icons: [{ src: "https://example.com", sizes: "51x51" }],
        )
      end

      assert_equal('icons[0]: The value of sizes must be an Array of Strings such as ["48x48"] or ["any"] (got String).', exception.message)
    end

    test "#to_h omits _meta when nil" do
      resource_template = ResourceTemplate.new(uri_template: "file:///{path}", name: "template_without_meta")

      refute resource_template.to_h.key?(:_meta)
    end

    test "#to_h includes _meta when present" do
      meta = { "application/vnd.ant.mcp-app" => { "csp" => "default-src 'self'" } }
      resource_template = ResourceTemplate.new(
        uri_template: "file:///{path}",
        name: "template_with_meta",
        meta: meta,
      )

      assert_equal meta, resource_template.to_h[:_meta]
    end

    test "#to_h omits annotations when nil" do
      resource_template = ResourceTemplate.new(uri_template: "file:///{path}", name: "template_without_annotations")

      refute resource_template.to_h.key?(:annotations)
    end

    test "#to_h includes annotations when present" do
      annotations = Annotations.new(audience: ["user"], priority: 0.8, last_modified: "2025-01-12T15:00:58Z")
      resource_template = ResourceTemplate.new(
        uri_template: "file:///{path}",
        name: "template_with_annotations",
        annotations: annotations,
      )

      expected = { audience: ["user"], priority: 0.8, lastModified: "2025-01-12T15:00:58Z" }
      assert_equal expected, resource_template.to_h[:annotations]
    end

    test "annotations given as a Hash are serialized as an Annotations instance is" do
      resource_template = ResourceTemplate.new(
        uri_template: "file:///{path}",
        name: "test",
        annotations: { audience: ["user"], priority: 0.8, last_modified: "2025-01-12T15:00:58Z" },
      )

      expected = { audience: ["user"], priority: 0.8, lastModified: "2025-01-12T15:00:58Z" }
      assert_kind_of Annotations, resource_template.annotations
      assert_equal expected, resource_template.to_h[:annotations]
    end

    test "annotations given as a Hash are validated" do
      error = assert_raises(ArgumentError) do
        ResourceTemplate.new(uri_template: "file:///{path}", name: "test", annotations: { audience: ["developers"] })
      end

      assert_equal 'The value of audience must be an array of "user" or "assistant".', error.message
    end

    test "a class-based template accepts the wire spelling of lastModified" do
      template_class = Class.new(ResourceTemplate) do
        annotations lastModified: "2025-01-12T15:00:58Z"
      end

      assert_equal({ lastModified: "2025-01-12T15:00:58Z" }, template_class.to_h[:annotations])
    end

    class UserProfileTemplate < ResourceTemplate
      uri_template "users://{user_id}/profile"
      title "User Profile"
      description "profile for a user"
      mime_type "application/json"

      class << self
        def contents(user_id:)
          [Resource::TextContents.new(uri: "users://#{user_id}/profile", mime_type: mime_type, text: "profile of #{user_id}")]
        end
      end
    end

    test "class-based .to_h emits the same keys as the equivalent instance" do
      instance = ResourceTemplate.new(
        uri_template: "users://{user_id}/profile",
        name: "user_profile_template",
        title: "User Profile",
        description: "profile for a user",
        mime_type: "application/json",
      )

      assert_equal instance.to_h, UserProfileTemplate.to_h
    end

    test "class-based name defaults to the snake_cased class name" do
      assert_equal "user_profile_template", UserProfileTemplate.name_value
    end

    test "explicit resource_template_name wins over the class name" do
      template_class = Class.new(UserProfileTemplate) do
        resource_template_name "custom_template"
      end

      assert_equal "custom_template", template_class.resource_template_name
      assert_equal "custom_template", template_class.name_value
    end

    test "subclasses of a configured class start clean" do
      subclass = Class.new(UserProfileTemplate)

      assert_nil subclass.uri_template
      assert_nil subclass.title
      assert_nil subclass.description
      assert_nil subclass.mime_type
    end

    test ".contents raises AbstractMethodError unless implemented" do
      template_class = Class.new(ResourceTemplate)

      assert_raises(AbstractMethodError) { template_class.contents(user_id: "42") }
    end

    test ".match_uri extracts a single template variable" do
      assert_equal({ user_id: "42" }, UserProfileTemplate.match_uri("users://42/profile"))
    end

    test ".match_uri extracts multiple template variables" do
      template_class = Class.new(ResourceTemplate) do
        uri_template "repos://{owner}/{repo}"
      end

      assert_equal({ owner: "octo", repo: "sdk" }, template_class.match_uri("repos://octo/sdk"))
    end

    test ".match_uri returns an empty hash for an exact match without variables" do
      template_class = Class.new(ResourceTemplate) do
        uri_template "config://app"
      end

      assert_equal({}, template_class.match_uri("config://app"))
    end

    test ".match_uri returns nil when the URI does not match" do
      assert_nil UserProfileTemplate.match_uri("users://42/settings")
      assert_nil UserProfileTemplate.match_uri("posts://42/profile")
    end

    test ".match_uri variables do not cross path separators" do
      assert_nil UserProfileTemplate.match_uri("users://42/extra/profile")
    end

    test ".match_uri gives each variable of one path segment as much as it can from left to right" do
      template_class = Class.new(ResourceTemplate) do
        uri_template "file:///{name}.{ext}"
      end
      adjacent = Class.new(ResourceTemplate) do
        uri_template "x://{a}{b}-{c}/end"
      end

      assert_equal({ name: "archive.tar", ext: "gz" }, template_class.match_uri("file:///archive.tar.gz"))
      assert_nil template_class.match_uri("file:///archive")
      assert_nil template_class.match_uri("file:///.gz")
      assert_equal({ a: "p-q", b: "r", c: "s" }, adjacent.match_uri("x://p-qr-s/end"))
      assert_nil adjacent.match_uri("x://p-s/end")
    end

    test ".match_uri keeps the last value of a variable name used twice" do
      template_class = Class.new(ResourceTemplate) do
        uri_template "x://{id}/copy/{id}"
      end

      assert_equal({ id: "2" }, template_class.match_uri("x://1/copy/2"))
    end

    test ".match_uri agrees with the equivalent pattern on generated templates and URIs" do
      # The pattern is what `match_uri` was implemented with; the generated inputs cover literals with and without `/`,
      # adjacent variables, repeated names and text that only looks like a variable.
      random = Random.new(20261111)
      alphabet = ["a", "b", ".", "-", "/", "x", "{", "}"]
      literals = ["", "a", ".", "-", "/", "a/", "/a", ".a", "//", "/x/", "{a", "{?q}", "a/b/a"]

      2000.times do
        template = +literals.sample(random: random)
        random.rand(0..4).times { template << "{#{["a", "b", "c"].sample(random: random)}}" << literals.sample(random: random) }
        template_class = Class.new(ResourceTemplate) { uri_template template }
        groups = Regexp.escape(template).gsub(/\\\{([A-Za-z_]\w*)\\\}/) { "(?<#{Regexp.last_match(1)}>[^/]+)" }
        pattern = /\A#{groups}\z/
        filled = template.gsub(/\{([A-Za-z_]\w*)\}/) { Array.new(random.rand(1..4)) { alphabet.sample(random: random) }.join }
        scrambled = Array.new(random.rand(0..12)) { alphabet.sample(random: random) }.join

        [filled, scrambled].each do |uri|
          match = pattern.match(uri)
          expected = match.named_captures.transform_keys(&:to_sym) if match && !uri.split("/").include?("..")

          if expected.nil?
            assert_nil(template_class.match_uri(uri), "#{template.inspect} on #{uri.inspect}")
          else
            assert_equal(expected, template_class.match_uri(uri), "#{template.inspect} on #{uri.inspect}")
          end
        end
      end
    end

    test ".match_uri answers a long run of separators without a backtracking search" do
      # With the pattern, Ruby before 3.2 takes time cubic in the length of this URI: minutes at this size.
      template_class = Class.new(ResourceTemplate) do
        uri_template "x://{a}-{b}-{c}/end"
      end

      assert_nil template_class.match_uri("x://#{"-" * 20_000}/")
      assert_equal(
        { a: "-" * 19_996, b: "-", c: "-" },
        template_class.match_uri("x://#{"-" * 20_000}/end"),
      )
    end

    test ".match_uri returns nil for a URI that is not a String or not valid in its encoding" do
      assert_nil UserProfileTemplate.match_uri(42)
      assert_nil UserProfileTemplate.match_uri(nil)
      assert_nil UserProfileTemplate.match_uri("users://4\xFF/profile".dup.force_encoding(Encoding::UTF_8))
    end

    test ".match_uri matches no URI whose value holds a dot-dot segment or a NUL, also percent-encoded" do
      template = ResourceTemplate.define(uri_template: "file:///docs/{dir}/{name}", name: "doc")

      ["..", "%2e%2e", "%2E.", "..%2Fetc", "a%2F..%2Fb", "..%5Cetc", "a%00", "a\u0000b"].each do |value|
        assert_nil(template.match_uri("file:///docs/#{value}/a.txt"), value)
        assert_nil(template.match_uri("file:///docs/sub/#{value}"), value)
      end
    end

    test ".match_uri matches no URI whose dot-dot segment is made of two values, or of a literal and a value" do
      assert_nil(ResourceTemplate.define(uri_template: "f:///d/{a}{b}/{c}", name: "t").match_uri("f:///d/../x"))
      assert_nil(ResourceTemplate.define(uri_template: "f:///d/.{dir}/{c}", name: "t").match_uri("f:///d/../x"))
      assert_nil(ResourceTemplate.define(uri_template: "f:///d/{name}.{ext}", name: "t").match_uri("f:///d/..%2Fx"))
    end

    test ".match_uri matches no URI whose dot-dot segment is followed by a query or a fragment" do
      template = ResourceTemplate.define(uri_template: "file:///docs/{name}", name: "doc")

      ["..?x", "..#x", "%2e%2e?x", "..%3Fx", "..%23x"].each do |value|
        assert_nil(template.match_uri("file:///docs/#{value}"), value)
      end
      assert_equal({ name: "a..?x" }, template.match_uri("file:///docs/a..?x"))
    end

    test ".match_uri matches no URI whose dot-dot segment follows the colon of the scheme" do
      template = ResourceTemplate.define(uri_template: "docs:{dir}/{name}", name: "doc")

      assert_nil(template.match_uri("docs:../a.txt"))
      assert_nil(template.match_uri("docs:%2e%2e/a.txt"))
      assert_nil(ResourceTemplate.define(uri_template: "docs%3A{dir}/{name}", name: "doc").match_uri("docs%3A../a.txt"))
      assert_equal({ dir: "a:..b", name: "a.txt" }, template.match_uri("docs:a:..b/a.txt"))
    end

    test ".match_uri reads a URI in another encoding by its characters" do
      template = ResourceTemplate.define(uri_template: "f:/{x}", name: "t")
      value = "\u30BD..".encode("Windows-31J")

      assert_equal({ x: value }, template.match_uri("f:/".encode("Windows-31J") + value))
      refute_respond_to(ResourceTemplate, :path_traversal?)
    end

    test ".match_uri keeps a value with dots or an encoded separator that climbs nowhere" do
      template = ResourceTemplate.define(uri_template: "file:///docs/{dir}/{name}", name: "doc")

      [".", "...", "a..b", "..a", "a%2Fb", "%E3%81%82", "%zz", "%"].each do |value|
        assert_equal({ dir: value, name: "a.txt" }, template.match_uri("file:///docs/#{value}/a.txt"), value)
      end
    end

    test ".match_uri returns nil when uri_template is not set" do
      template_class = Class.new(ResourceTemplate)

      assert_nil template_class.match_uri("users://42/profile")
    end

    test ".match_uri escapes regex metacharacters in literal parts" do
      template_class = Class.new(ResourceTemplate) do
        uri_template "file:///data.v1/{name}"
      end

      assert_equal({ name: "foo" }, template_class.match_uri("file:///data.v1/foo"))
      assert_nil template_class.match_uri("file:///dataXv1/foo")
    end

    test ".match_uri treats unsupported RFC 6570 operators as literals" do
      template_class = Class.new(ResourceTemplate) do
        uri_template "search://items{?query}"
      end

      assert_nil template_class.match_uri("search://items?query=foo")
      assert_equal({}, template_class.match_uri("search://items{?query}"))
    end

    test ".match_uri matches the literal text of a template as written and percent-encoded" do
      {
        "wiki://caf\u00E9/{page}" => ["wiki://caf\u00E9/home", "wiki://caf%C3%A9/home"],
        "file:///Team Notes/{page}" => ["file:///Team Notes/home", "file:///Team%20Notes/home"],
        "docs://{page}/\u{1F600}" => ["docs://home/\u{1F600}", "docs://home/%F0%9F%98%80"],
      }.each do |uri_template, uris|
        template = ResourceTemplate.define(uri_template: uri_template, name: "t")

        uris.each { |uri| assert_equal({ page: "home" }, template.match_uri(uri), uri) }
      end
    end

    test ".match_uri matches neither lowercase escapes nor literal text in two spellings" do
      template = ResourceTemplate.define(uri_template: "x://caf\u00E9/{page}/a b", name: "t")

      assert_equal({ page: "home" }, template.match_uri("x://caf%C3%A9/home/a%20b"))
      assert_nil(template.match_uri("x://caf%c3%a9/home/a%20b"))
      assert_nil(template.match_uri("x://caf%C3%A9/home/a b"))
    end

    test "resources/read serves a percent-encoded URI from the first registered template that matches it" do
      notes = ResourceTemplate.define(uri_template: "file:///Team Notes/{page}", name: "notes") do |page:|
        [{ uri: "file:///Team%20Notes/#{page}", text: "notes" }]
      end
      any = ResourceTemplate.define(uri_template: "file:///{dir}/{page}", name: "any") do |dir:, page:|
        [{ uri: "file:///#{dir}/#{page}", text: "any" }]
      end

      texts = [[notes, any], [any, notes]].map do |resource_templates|
        server = Server.new(name: "test_server", resource_templates: resource_templates)
        response = server.handle({ jsonrpc: "2.0", id: 1, method: "resources/read", params: { uri: "file:///Team%20Notes/a" } })
        response.dig(:result, :contents, 0, :text)
      end

      assert_equal(["notes", "any"], texts)
    end

    test ".match_uri leaves a value as it is in the URI when the literal text is percent-encoded" do
      template = ResourceTemplate.define(uri_template: "wiki://caf\u00E9/{page}", name: "t")

      assert_equal({ page: "a%20b" }, template.match_uri("wiki://caf%C3%A9/a%20b"))
    end

    test ".match_uri encodes neither reserved characters nor text that is percent-encoded already" do
      assert_nil(ResourceTemplate.define(uri_template: "x://a b/{c}", name: "t").match_uri("x://a%20b%2Fd"))
      assert_nil(ResourceTemplate.define(uri_template: "x://a%20b/{c}", name: "t").match_uri("x://a%2520b/d"))
      assert_nil(ResourceTemplate.define(uri_template: "x://a b{?q}", name: "t").match_uri("x://a%20b%7B?q%7D"))
    end

    test ".match_uri matches no dot-dot segment or NUL of a percent-encoded literal text" do
      template = ResourceTemplate.define(uri_template: "file:///Team Notes/{dir}/{name}", name: "t")

      ["..", "%2e%2e", "..%2Fetc", "..%5Cetc", "a%00"].each do |value|
        assert_nil(template.match_uri("file:///Team%20Notes/#{value}/a.txt"), value)
      end
      assert_nil(ResourceTemplate.define(uri_template: "x:///\u0000/{name}", name: "t").match_uri("x:///%00/a"))
    end

    test ".match_uri encodes the literal text of a class that has a method named format" do
      template = ResourceTemplate.define(uri_template: "x:/a b/{name}", name: "t")
      template.define_singleton_method(:format) { "text" }

      assert_equal({ name: "c" }, template.match_uri("x:/a%20b/c"))
    end

    test ".match_uri keeps a literal text that has no form in UTF-8 as it is written" do
      template = ResourceTemplate.define(uri_template: "x:/\xFF/{name}".b, name: "t")

      assert_equal({ name: "a" }, template.match_uri("x:/\xFF/a".b))

      partly = ResourceTemplate.define(uri_template: "x:/a b/{name}\xFF".b, name: "t")

      assert_nil(partly.match_uri("x:/a%20b/abc\u00E9"))
      assert_nil(partly.match_uri("x:/a%20b/abc\xFF".b))
    end

    test "re-setting uri_template invalidates the compiled pattern" do
      template_class = Class.new(ResourceTemplate) do
        uri_template "old://{id}"
      end
      assert_equal({ id: "1" }, template_class.match_uri("old://1"))

      template_class.uri_template("new://{id}")

      assert_nil template_class.match_uri("old://1")
      assert_equal({ id: "2" }, template_class.match_uri("new://2"))
    end

    test ".define creates a template class whose block implements contents" do
      template_class = ResourceTemplate.define(
        uri_template: "items://{item_id}",
        name: "item_template",
        mime_type: "text/plain",
      ) do |item_id:|
        [Resource::TextContents.new(uri: "items://#{item_id}", mime_type: mime_type, text: "item #{item_id}")]
      end

      assert_equal "items://{item_id}", template_class.uri_template
      assert_equal "item_template", template_class.name_value

      contents = template_class.contents(item_id: "7")
      assert_equal 1, contents.size
      assert_equal "item 7", contents.first.text
    end
  end
end
