# frozen_string_literal: true

require "test_helper"

module MCP
  class Tool
    class SchemaTest < ActiveSupport::TestCase
      setup do
        Schema::VALIDATION_CACHE.clear
      end

      test "validates a schema once and reuses the result for identical schemas" do
        JSONSchemer::Schema.any_instance.expects(:validate_schema).once.returns([])

        schema = { properties: { validates_once: { type: "string" } } }
        InputSchema.new(schema)
        InputSchema.new(schema)
      end

      test "validates distinct schemas separately" do
        JSONSchemer::Schema.any_instance.expects(:validate_schema).twice.returns([])

        InputSchema.new(properties: { distinct_a: { type: "string" } })
        InputSchema.new(properties: { distinct_b: { type: "string" } })
      end

      test "a cache hit still yields a usable, validated schema" do
        schema = { properties: { cache_hit: { type: "string" } }, required: ["cache_hit"] }
        InputSchema.new(schema)
        cached = InputSchema.new(schema)

        assert_equal(
          {
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            type: "object",
            properties: { cache_hit: { type: "string" } },
            required: ["cache_hit"],
          },
          cached.to_h,
        )
        assert_nil(cached.validate_arguments(cache_hit: "value"))
        assert_raises(InputSchema::ValidationError) do
          cached.validate_arguments(cache_hit: 123)
        end
      end

      test "an invalid schema raises every time and is not cached" do
        invalid = { properties: { not_cached: { type: "invalid_type" } } }

        assert_raises(ArgumentError) { InputSchema.new(invalid) }
        assert_raises(ArgumentError) { InputSchema.new(invalid) }
      end

      test "a schema nested deeper than MAX_SCHEMA_DEPTH raises" do
        # SEP-2106 resource bounds: unbounded nesting would make downstream validation arbitrarily expensive.
        # Each wrapping adds two levels (the schema hash and its `properties` hash), so this is the smallest
        # nesting that exceeds MAX_SCHEMA_DEPTH.
        wrappings = Schema::MAX_SCHEMA_DEPTH / 2 + 1
        schema = { type: "string" }
        wrappings.times do
          schema = { type: "object", properties: { child: schema } }
        end

        error = assert_raises(ArgumentError) { InputSchema.new(schema) }
        assert_match(/maximum depth/, error.message)
      end

      test "a schema with more subschema objects than MAX_SUBSCHEMA_COUNT raises" do
        properties = {}
        (Schema::MAX_SUBSCHEMA_COUNT + 1).times do |i|
          properties[:"property_#{i}"] = { type: "string" }
        end

        error = assert_raises(ArgumentError) { InputSchema.new(properties: properties) }
        assert_match(/subschema/, error.message)
      end

      test "rejects a $ref pointing outside the schema document" do
        # SEP-2106 requires same-document `$ref` resolution only; a remote URI or a sibling file must never trigger network
        # or file access.
        error = assert_raises(ArgumentError) do
          InputSchema.new(properties: { foo: { "$ref": "https://example.com/schema.json#/defs/bar" } })
        end
        assert_match(/same-document/, error.message)

        assert_raises(ArgumentError) do
          InputSchema.new(properties: { foo: { "$ref": "other.json#/defs/bar" } })
        end
      end

      test "rejects a $dynamicRef pointing outside the schema document" do
        # 2020-12 allows `$dynamicRef` to carry an absolute URI too, so the same-document restriction must cover it as well as `$ref`.
        error = assert_raises(ArgumentError) do
          InputSchema.new(properties: { foo: { "$dynamicRef": "https://example.com/schema.json#meta" } })
        end
        assert_match(/same-document/, error.message)
        assert_match(/\$dynamicRef/, error.message)
      end

      test "accepts a same-document $ref" do
        assert_nothing_raised do
          InputSchema.new(
            "$defs": { bar: { type: "string" } },
            properties: { foo: { "$ref": "#/$defs/bar" } },
          )
        end
      end

      test "ValidationCache evicts the oldest entry beyond its max size" do
        cache = Schema::ValidationCache.new(max_size: 2)
        cache.store("a")
        cache.store("b")
        cache.store("c")

        refute cache.validated?("a")
        assert cache.validated?("b")
        assert cache.validated?("c")
      end

      test "ValidationCache#clear empties the cache" do
        cache = Schema::ValidationCache.new
        cache.store("a")
        cache.clear

        refute cache.validated?("a")
      end

      test "pattern anchors match only at the start and end of the value" do
        ["abc\nx", "1\nabc", "abc\n"].each do |value|
          refute pattern_matches?("^[A-Za-z]{3}$", value), value.inspect
        end
        assert pattern_matches?("^[A-Za-z]{3}$", "abc")
      end

      test "patternProperties keys and propertyNames use the same anchors as pattern" do
        pattern_properties = InputSchema.new(
          patternProperties: { "^[a-z]+$" => { type: "string" } },
          additionalProperties: false,
        )
        assert_nil pattern_properties.validate_arguments("abc" => "x")
        assert_raises(InputSchema::ValidationError) { pattern_properties.validate_arguments("abc\nx" => "x") }

        property_names = InputSchema.new(propertyNames: { pattern: "^[a-z]+$" })
        assert_nil property_names.validate_arguments("abc" => "x")
        assert_raises(InputSchema::ValidationError) { property_names.validate_arguments("abc\nx" => "x") }
      end

      test "a patternProperties key may use a Unicode property" do
        schema = InputSchema.new(patternProperties: { "^\\p{L}+$" => { type: "string" } }, additionalProperties: false)
        assert_nil schema.validate_arguments("abc" => "x")
        assert_raises(InputSchema::ValidationError) { schema.validate_arguments("1" => "x") }
      end

      test "output schemas use the same anchors as input schemas" do
        output_schema = OutputSchema.new(properties: { id: { type: "string", pattern: "^[a-z]+$" } })
        assert_nil output_schema.validate_result(id: "abc")
        assert_raises(OutputSchema::ValidationError) { output_schema.validate_result(id: "abc\nx") }
      end

      test "a pattern under not is negated with the same anchors" do
        schema = InputSchema.new(properties: { id: { type: "string", not: { pattern: "^abc$" } } })
        assert_nil schema.validate_arguments(id: "abc\nx")
      end

      test "anchors inside groups and lookarounds match only at the start and end of the value" do
        refute pattern_matches?("a(?=$)", "a\n")
        refute pattern_matches?("(?:a$)", "a\n")
        refute pattern_matches?("(?<=^a)b", "x\nab")
        refute pattern_matches?("^admin(?<=$)", "admin\nextra")
        assert pattern_matches?("^a(?<!$)", "a\n")
        refute pattern_matches?("^a(?<!$)", "a")
        refute pattern_matches?("(?<!$)x$", "x\n")
        refute pattern_matches?("(?<=a$)b|c$", "c\n")
        refute pattern_matches?("^a(?:(?<=$))", "a\n")
        refute pattern_matches?("^a(?:(?<=$))+", "a\n")
      end

      test "a $ sharing a lookbehind with other content keeps matching at a line break" do
        assert pattern_matches?("(?<=a$)\\n", "a\n")
        assert pattern_matches?("(?<=(?:a|$))b", "ab")
        assert pattern_matches?("(?<=(?:a$))\\n$", "a\n")
        assert pattern_matches?("a$|(?<=b$)\\n", "b\n")
        assert pattern_matches?("(?<=a(?:$))\\n", "a\n")
        refute pattern_matches?("(?<!a(?:$))\\n", "a\n")
        assert pattern_matches?("(?<!a(?:$))\\n", "b\n")
        assert pattern_matches?("^a(?<=a(?<=$))", "a\n")
      end

      test "dot does not match line terminators" do
        ["\n", "\r", "\u2028", "\u2029"].each do |value|
          refute pattern_matches?("^.$", value), value.inspect
        end
        assert pattern_matches?("^.$", "\u0085")
      end

      test "whitespace classes follow ECMA-262" do
        assert pattern_matches?("^a\\sb$", "a\u00A0b")
        assert pattern_matches?("^[\\s]+$", "\u00A0\u3000\uFEFF")
        assert pattern_matches?("^[^\\S]+$", "\u2029")
        refute pattern_matches?("^\\S+$", "a\u00A0b")
        refute pattern_matches?("^\\s$", "\u0085")
      end

      test "word boundaries consider only ASCII word characters" do
        assert pattern_matches?("\\bfoo", "\u00E9foo")
        assert pattern_matches?("^\\B\u00E9$", "\u00E9")
        refute pattern_matches?("^\\b\u00E9$", "\u00E9")
        refute pattern_matches?("^a\\B\u00E9$", "a\u00E9")
        assert pattern_matches?("[\\b]", "\b")
      end

      test "quantifiers and other expressions survive the rewrite" do
        assert pattern_matches?("^.*$", "")
        assert pattern_matches?("^.*$", "abc")
        refute pattern_matches?("^.{2}$", "a")
        assert pattern_matches?("^\\S+$", "abc")
        assert pattern_matches?("a\\s{2}b", "a  b")
        refute pattern_matches?("a\\s{2}b", "a b")
        assert pattern_matches?("^\\s+?$", "  ")
        assert pattern_matches?("(?:\\b)+a", "a")
        assert pattern_matches?("^\u00E9.\\s$", "\u00E9x ")
        assert pattern_matches?("^\u{1F600}.$", "\u{1F600}x")
        assert pattern_matches?("^\\^[.]\\$$", "^.$")
        refute pattern_matches?("^\\^[.]\\$$", "^x$")
        assert pattern_matches?("^(?<word>[a-z]+)|[0-9]$", "abc")
      end

      test "a pattern is rewritten once per schema, not on every validation" do
        schema = InputSchema.new(patternProperties: { "^[a-z]+$" => { type: "string" } })
        parsed = Regexp::Parser.parse("^[a-z]+$")
        Regexp::Parser.expects(:parse).with("^[a-z]+$").once.returns(parsed)

        3.times { schema.validate_arguments("abc" => "x") }
      end

      test "arguments with a value that takes too long to match a pattern are refused" do
        skip("Ruby 3.1 and earlier have no timeout for a match") unless Regexp.respond_to?(:timeout)

        message = "the value took too long to match a pattern of the schema"
        backreference = { type: "string", pattern: "^(a+)+\\1b$" }
        definition = { properties: { text: backreference }, patternProperties: { "^(x+)+\\1y$" => {} } }
        slow = "#{"a" * 40}bc"
        configured = Regexp.timeout
        begin
          Regexp.timeout = nil
          assert_in_delta(1.0, Schema.const_get(:EcmaPattern).to_regexp("^a$").timeout)
          with_its_own_limit = InputSchema.new(definition.merge(title: "defined without a limit of the application"))

          Regexp.timeout = 0.05
          assert_nil(Schema.const_get(:EcmaPattern).to_regexp("^a$").timeout)
          input = InputSchema.new(definition)
          assert_equal("Invalid arguments: #{message}", message_of(input, text: slow))
          assert_equal("Invalid arguments: #{message}", message_of(input, "#{"x" * 40}yz" => 1))
          assert_nil(message_of(input, text: "aab"))
          error = assert_raises(OutputSchema::ValidationError) { OutputSchema.new(properties: { text: backreference }).validate_result(text: slow) }
          assert_equal("Invalid result: #{message}", error.message)

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          assert_equal("Invalid arguments: #{message}", message_of(with_its_own_limit, text: slow))
          assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 0.9)
        ensure
          Regexp.timeout = configured
        end
      end

      test "a schema that refers to itself does not grow with the values validated" do
        schema = InputSchema.new(
          properties: { tree: { "$ref": "#/$defs/node" } },
          "$defs": {
            node: { type: "object", properties: { left: { "$ref": "#/$defs/node" }, right: { "$ref": "#/$defs/node" } } },
          },
        )
        # The first calls resolve the references and look up what an error says, which the schema does keep.
        schema.validate_arguments(tree: { left: {}, right: {} })
        assert_raises(InputSchema::ValidationError) { schema.validate_arguments(tree: 1) }
        size = reachable_object_count(schema)

        schema.validate_arguments(tree: { left: { right: { left: {} } }, right: { right: {} } })
        assert_raises(InputSchema::ValidationError) { schema.validate_arguments(tree: { right: { left: { left: 1 } } }) }

        assert_equal(size, reachable_object_count(schema))
      end

      test "a reference to a place outside the schema keywords is resolved before the first value is validated" do
        schema = InputSchema.new(
          properties: {
            value: { allOf: [{ "$ref": "#/$defs/inner" }, { "$ref": "#/elsewhere" }, { "$ref": "#/$defs/inner" }] },
          },
          "$defs": {
            inner: { "$id": "inner", "$dynamicRef": "#node", "$defs": { node: { "$dynamicAnchor": "node", type: "integer" } } },
          },
          elsewhere: { "$defs": { node: { "$dynamicAnchor": "node", type: "string" } } },
        )

        first = assert_raises(InputSchema::ValidationError) { schema.validate_arguments(value: 1) }
        second = assert_raises(InputSchema::ValidationError) { schema.validate_arguments(value: 1) }

        assert_equal("Invalid arguments: value at `/value` is not a string, value at `/value` is not a string", first.message)
        assert_equal(first.message, second.message)
      end

      test "a reference that is not a string is refused by the meta schema before it is resolved" do
        error = assert_raises(ArgumentError) { InputSchema.new(properties: { value: { "$ref": 5 } }) }

        assert_equal("Invalid JSON Schema: value at `/properties/value/$ref` is not a string", error.message)
      end

      test "a schema that an equal one has made known as valid has its references resolved as well" do
        definition = {
          properties: { value: { allOf: [{ "$ref": "#/$defs/inner" }, { "$ref": "#/elsewhere/known" }, { "$ref": "#/$defs/inner" }] } },
          "$defs": {
            inner: { "$id": "inner", "$dynamicRef": "#node", "$defs": { node: { "$dynamicAnchor": "node", type: "integer" } } },
          },
          elsewhere: { known: { "$defs": { node: { "$dynamicAnchor": "node", type: "string" } } } },
        }
        InputSchema.new(definition)
        schema = InputSchema.new(definition)

        first = assert_raises(InputSchema::ValidationError) { schema.validate_arguments(value: 1) }
        second = assert_raises(InputSchema::ValidationError) { schema.validate_arguments(value: 1) }

        assert_equal(first.message, second.message)
      end

      test "a reference by anchor is resolved after the target that holds the anchor has been compiled" do
        [[:first, :second], [:second, :first]].each do |by_anchor, by_pointer|
          schema = InputSchema.new(
            properties: { by_anchor => { "$ref": "#named" }, by_pointer => { "$ref": "#/elsewhere" } },
            elsewhere: { "$anchor": "named", type: "string" },
          )

          schema.validate_arguments(by_anchor => "one")
          error = assert_raises(InputSchema::ValidationError) { schema.validate_arguments(by_anchor => 1) }
          assert_equal("Invalid arguments: value at `/#{by_anchor}` is not a string", error.message)
        end
      end

      test "a reference whose target is not a schema or cannot be compiled is refused when the schema is defined" do
        [{ allOf: 1 }, { pattern: {} }, { "$ref": "#/nowhere" }, { "$ref": 1 }, { "$dynamicRef": nil }, { "$schema": "json-schemer://schema#/elsewhere" }, 1, nil, "text", []].each do |target|
          error = assert_raises(ArgumentError) { InputSchema.new("$ref": "#/elsewhere", elsewhere: target) }
          assert_match(/\AInvalid JSON Schema: the reference (?:"#\/(?:elsewhere|nowhere)"|1|nil) does not lead to a valid schema\.\z/, error.message)
        end
      end

      test "a subschema that declares an OpenAPI dialect is refused when the schema is defined" do
        dialect = "https://spec.openapis.org/oas/3.1/dialect/base"
        json_schema = { "https://json-schema.org/draft/2020-12/vocab/core" => true, "https://json-schema.org/draft/2020-12/vocab/applicator" => true }
        vocabulary = { "https://json-schema.org/draft/2020-12/vocab/core" => true, "https://spec.openapis.org/oas/3.1/vocab/base" => false }
        [
          { properties: { pet: { "$schema": dialect, type: "object" } } },
          { properties: { pet: { "$ref": "#/elsewhere" } }, elsewhere: { "$id": "pets", "$schema": dialect, discriminator: { propertyName: "kind" } } },
          { properties: { pet: { "$schema": "https://example.com/dialect" } }, "$defs": { dialect: { "$id": "https://example.com/dialect", "$vocabulary": vocabulary } } },
          { properties: { pet: { "$ref": "#/later" } }, later: { "$schema": "json-schemer://schema#/elsewhere/0" }, elsewhere: [{ "$vocabulary": json_schema, allOf: [{ "$schema": dialect }] }] },
          { properties: { pet: { "$schema": "json-schemer://openapi30/schema" } } },
        ].each do |definition|
          error = assert_raises(ArgumentError) { InputSchema.new(definition) }
          assert_equal("Invalid JSON Schema: the OpenAPI dialects are not supported.", error.message)
        end
      end

      test "a meta schema inside the schema, which only a `$schema` compiles, has its references resolved as well" do
        vocabulary = { "https://json-schema.org/draft/2020-12/vocab/core" => true, "https://json-schema.org/draft/2020-12/vocab/applicator" => true }
        error = assert_raises(ArgumentError) do
          InputSchema.new(
            properties: { value: { "$ref": "#/later" } },
            later: { "$schema": "json-schemer://schema#/elsewhere/0" },
            elsewhere: [{ "$vocabulary": vocabulary, properties: { inner: { "$ref": "#/nowhere" } } }],
          )
        end

        assert_equal("Invalid JSON Schema: the reference \"#/nowhere\" does not lead to a valid schema.", error.message)
      end

      test "a reference that does not lead to a schema is refused when the schema is defined" do
        ["#/$defs/missing", "#missing", "#/type", "#/type/of"].each do |reference|
          ["$ref", "$dynamicRef"].each do |keyword|
            error = assert_raises(ArgumentError) { InputSchema.new(properties: { value: { keyword => reference } }) }
            assert_equal("Invalid JSON Schema: the reference #{reference.inspect} does not lead to a valid schema.", error.message)
          end
        end
      end

      test "validating a schema that refers to itself from two alternatives does not double with each level of the value" do
        expression = { "$ref": "#/$defs/expression" }
        schema = InputSchema.new(
          properties: { expression: expression },
          "$defs": {
            expression: {
              anyOf: [
                { type: "number" },
                { type: "object", properties: { op: { const: "add" }, left: expression }, required: ["op", "left"] },
                { type: "object", properties: { op: { const: "mul" }, left: expression }, required: ["op", "left"] },
              ],
            },
          },
        )
        levels = 12
        nested = ->(leaf) { levels.times.reduce(leaf) { |left, level| { op: level.even? ? "add" : "mul", left: left } } }
        evaluations = 0
        target = schema.send(:schemer).parsed.fetch("$defs").parsed.fetch("expression")
        target.define_singleton_method(:validate_instance) do |*arguments|
          evaluations += 1
          super(*arguments)
        end

        assert_nil(message_of(schema, expression: nested.call(1)))
        assert_includes(message_of(schema, expression: nested.call("one")), "further errors omitted")
        # Once for each level and for the leaf, in each of the two validations.
        assert_equal(2 * (levels + 1), evaluations)
      end

      test "a definition that declares its dialect does not double the validations with each level either" do
        in_definitions = "#/$defs/expression"
        # The meta schema refuses `$recursiveAnchor: true` under a schema keyword, so that one sits under another member.
        elsewhere = "#/shapes/expression"
        [
          ["https://json-schema.org/draft/2020-12/schema", in_definitions, { "$ref": in_definitions }, {}],
          ["https://json-schema.org/draft/2019-09/schema", in_definitions, { "$ref": in_definitions }, {}],
          ["https://json-schema.org/draft/2019-09/schema", elsewhere, { "$recursiveRef": "#" }, { "$id": "expression", "$recursiveAnchor": true }],
          ["http://json-schema.org/draft-07/schema#", in_definitions, { "$ref": in_definitions }, {}],
          ["http://json-schema.org/draft-06/schema#", in_definitions, { "$ref": in_definitions }, {}],
          ["http://json-schema.org/draft-04/schema#", in_definitions, { "$ref": in_definitions }, {}],
        ].each do |dialect, pointer, left, declared|
          operation = ->(name) { { type: "object", properties: { op: { enum: [name] }, left: left }, required: ["op", "left"] } }
          definition = { "$schema": dialect, anyOf: [{ type: "number" }, operation.call("add"), operation.call("mul")] }.merge(declared)
          schema = InputSchema.new(properties: { expression: { "$ref": pointer } }, pointer.split("/")[1] => { expression: definition })
          levels = 12
          nested = ->(leaf) { levels.times.reduce(leaf) { |inner, level| { op: level.even? ? "add" : "mul", left: inner } } }
          evaluations = 0
          target = schema.send(:schemer).ref(pointer)
          target.define_singleton_method(:validate_instance) do |*arguments|
            evaluations += 1
            super(*arguments)
          end

          assert_nil(message_of(schema, expression: nested.call(1)), dialect)
          refute_nil(message_of(schema, expression: nested.call("one")), dialect)
          assert_equal(2 * (levels + 1), evaluations, "#{dialect} #{left.keys.first}")
        end
      end

      test "an integer is checked against multipleOf without being written out in decimal" do
        huge = 3 * 10**30
        draft7 = { "$schema": "http://json-schema.org/draft-07/schema#", multipleOf: 3 }
        schema = InputSchema.new(properties: { integer: { multipleOf: 3 }, decimal: { multipleOf: 0.1 }, draft7: { "$ref": "#/$defs/draft7" } }, "$defs": { draft7: draft7 })
        JSONSchemer::Draft202012::Vocab::Validation::MultipleOf.any_instance.expects(:BigDecimal).never

        assert_nil(message_of(schema, integer: huge, decimal: huge, draft7: huge))
        assert_nil(message_of(schema, integer: -6, decimal: 0, draft7: 0))
        assert_equal("Invalid arguments: number at `/integer` is not a multiple of: 3", message_of(schema, integer: huge + 1))
        assert_equal("Invalid arguments: number at `/draft7` is not a multiple of: 3", message_of(schema, draft7: huge + 1))
      end

      test "multipleOf gives an integer and the equal float the same answer for a divisor of 17 digits" do
        schema = InputSchema.new(properties: { small: { multipleOf: 0.1 + 0.2 }, large: { multipleOf: 1.0000000000000002e+16 } })

        assert_nil(message_of(schema, small: 3, large: 10**16))
        assert_nil(message_of(schema, small: 3.0, large: 1e16))
        [7_500_000_000_000_001, 7_500_000_000_000_001.0].each do |value|
          assert_equal("Invalid arguments: number at `/small` is not a multiple of: 0.30000000000000004", message_of(schema, small: value))
        end
      end

      test "multipleOf gives the answer of json_schemer under a BigDecimal.limit of the application" do
        schema = InputSchema.new(properties: { a: { multipleOf: 12 } })
        plain = JSONSchemer.schema({ "multipleOf" => 12 })
        configured = BigDecimal.limit(1)

        [10, 12, 20, 24].each do |value|
          assert_equal(plain.valid?(value), message_of(schema, a: value).nil?, "for #{value}")
        end
      ensure
        BigDecimal.limit(configured)
      end

      test "a multipleOf that is not a number, where the meta schema does not look, is not read as one" do
        schema = InputSchema.new(properties: { a: { "$ref": "#/extra" } }, extra: { multipleOf: "2" })

        assert_raises(TypeError) { schema.validate_arguments("a" => 6) }
      end

      test "multipleOf treats a decimal divisor and a decimal value as written" do
        schema = InputSchema.new(properties: { tenth: { multipleOf: 0.1 }, tiny: { multipleOf: 1e-7 }, half: { multipleOf: 2.5 } })

        assert_nil(message_of(schema, tenth: 1, tiny: 3, half: 5))
        assert_nil(message_of(schema, tenth: 0.3, tiny: 0.0000003, half: 7.5))
        assert_equal("Invalid arguments: number at `/half` is not a multiple of: 2.5", message_of(schema, half: 6))
        assert_equal("Invalid arguments: number at `/tenth` is not a multiple of: 0.1", message_of(schema, tenth: 0.35))
      end

      test "the content keywords annotate a string, which is not decoded or validated for them" do
        vocabulary = ["core", "applicator", "validation", "content"].to_h { |name| ["https://json-schema.org/draft/2020-12/vocab/#{name}", true] }
        payload = { type: "string", contentEncoding: "base64", contentMediaType: "application/json", contentSchema: { type: "array", items: { type: "integer" } } }
        schemas = [
          { properties: { payload: payload } },
          { properties: { payload: { "$ref": "#/$defs/payload" } }, "$defs": { payload: payload.merge("$schema": "http://json-schema.org/draft-07/schema#") } },
          { properties: { payload: { "$ref": "#/elsewhere" } }, elsewhere: payload },
          {
            properties: { payload: { "$ref": "#/$defs/entered" }, other: { "$ref": "#/later" } },
            later: { "$schema": "json-schemer://schema#/dialects/0" },
            dialects: [{ "$vocabulary": vocabulary, "$dynamicAnchor": "node", allOf: [payload] }],
            "$defs": { entered: { "$id": "entered", "$dynamicRef": "#node", "$defs": { own: { "$dynamicAnchor": "node" } } } },
          },
        ].flat_map { |definition| [InputSchema.new(definition), InputSchema.new(definition)] }
        JSONSchemer::ContentEncoding::BASE64.expects(:call).never
        JSONSchemer::ContentMediaType::JSON.expects(:call).never

        schemas.each do |schema|
          ["WyJub3QgYW4gaW50ZWdlciJd", "[\"not an integer\"]", "neither Base64 nor JSON"].each do |text|
            assert_nil(message_of(schema, payload: text), text)
          end
          assert_equal("Invalid arguments: value at `/payload` is not a string", message_of(schema, payload: 1))
        end
      end

      test "a reference reached again at the same place is validated again when other resources were entered on the way" do
        definition = {
          properties: {
            value: { allOf: [{ "$ref": "#/$defs/outer/$defs/inner/$defs/any" }, { "$ref": "#/$defs/outer" }] },
          },
          "$defs": {
            outer: {
              "$id": "outer",
              "$ref": "#/$defs/inner/$defs/any",
              "$defs": {
                node: { "$dynamicAnchor": "node", type: "string" },
                inner: {
                  "$id": "inner",
                  "$defs": { node: { "$dynamicAnchor": "node", type: "integer" }, any: { "$dynamicRef": "#node" } },
                },
              },
            },
          },
        }
        schema = InputSchema.new(definition)

        assert_equal("Invalid arguments: value at `/value` is not a string", message_of(schema, value: 1))
        [1, "one", nil].each do |value|
          assert_equal(message_of_json_schemer(definition, value: value), message_of(schema, value: value))
        end
      end

      test "a dynamic reference by anchor is not answered with the result for one by pointer to the same schema" do
        [["#/$defs/node", "#node"], ["#node", "#/$defs/node"]].each do |references|
          definition = {
            properties: { value: { "$ref": "#/$defs/inner" } },
            "$defs": {
              outer: { "$dynamicAnchor": "node", type: "string" },
              inner: {
                "$id": "inner",
                "$defs": { node: { "$dynamicAnchor": "node", type: "integer" } },
                allOf: references.map { |reference| { "$dynamicRef": reference } },
              },
            },
          }
          schema = InputSchema.new(definition)

          assert_equal("Invalid arguments: value at `/value` is not a string", message_of(schema, value: 1))
          assert_equal("Invalid arguments: value at `/value` is not an integer", message_of(schema, value: "one"))
        end
      end

      test "a reference reached for a property name is not answered with the result for the object at the same place" do
        definition = {
          allOf: [{ "$ref": "#/$defs/object_or_short" }],
          propertyNames: { "$ref": "#/$defs/object_or_short" },
          "$defs": { object_or_short: { anyOf: [{ type: "object" }, { maxLength: 2 }] } },
        }
        schema = InputSchema.new(definition)

        assert_nil(message_of(schema, ab: 1))
        refute_nil(message_of(schema, abc: 1))
        assert_equal(message_of_json_schemer(definition, abc: 1), message_of(schema, abc: 1))
      end

      test "the result for a property name is found without going through those for the other names of its object" do
        schema = InputSchema.new(propertyNames: { "$ref": "#/$defs/name" }, "$defs": { name: { maxLength: 8 } })
        reused = Schema.const_get(:ReusedReference)
        entries = reused.method(:entries)
        lists = []
        reused.define_singleton_method(:entries) { |*arguments| entries.call(*arguments).tap { |list| lists << list } }

        assert_nil(message_of(schema, Array.new(50) { |index| ["name#{index}", index] }.to_h))
        assert_equal(50, lists.size)
        assert_equal([1], lists.map(&:size).uniq)
      ensure
        reused.define_singleton_method(:entries, entries)
      end

      test "the results kept at one place are looked up by the resources entered, not searched one by one" do
        resources = (0...4).to_h do |index|
          [
            "r#{index}",
            {
              "$id": "https://example.com/r#{index}",
              "$defs": { own: { "$dynamicAnchor": "node" } },
              type: "object",
              properties: { op: { const: index }, left: { "$dynamicRef": "#node" } },
              required: ["op", "left"],
            },
          ]
        end
        alternatives = resources.keys.map { |key| { "$ref": "#/$defs/#{key}" } }
        schema = InputSchema.new(
          "$dynamicAnchor": "node",
          properties: { value: { anyOf: [{ type: "number" }] + alternatives } },
          "$defs": resources,
        )
        reused = Schema.const_get(:ReusedReference)
        entries = reused.method(:entries)
        kept = []
        reused.define_singleton_method(:entries) { |*arguments| entries.call(*arguments).tap { |results| kept << results } }

        assert_nil(message_of(schema, value: { op: 3, left: { value: { op: 3, left: { value: 1 } } } }))
        assert(kept.all?(Hash))
        assert_operator(kept.map(&:size).max, :>, 1)
      ensure
        reused.define_singleton_method(:entries, entries)
      end

      test "a result is not used again in another validation or by another thread" do
        node = { "$ref": "#/$defs/node" }
        schema = InputSchema.new(
          properties: { node: node },
          "$defs": { node: { anyOf: [{ type: "integer" }, { type: "object", properties: { left: node, right: node } }] } },
        )
        valid = { node: { left: { left: 1, right: 2 }, right: 2 } }
        invalid = { node: { left: { left: 1, right: "one" }, right: 2 } }

        expected = [nil, message_of(schema, invalid)]
        refute_nil(expected.last)

        messages = Array.new(8) do |index|
          Thread.new { Array.new(50) { message_of(schema, index.even? ? valid : invalid) } }
        end.map(&:value)

        messages.each_with_index { |each_time, index| assert_equal([expected[index % 2]], each_time.uniq) }
      end

      private

      def message_of(schema, arguments)
        schema.validate_arguments(arguments)
        nil
      rescue InputSchema::ValidationError => e
        e.message
      end

      def message_of_json_schemer(definition, arguments)
        plain = JSONSchemer.schema(
          JSON.parse(JSON.generate(definition.merge(type: "object"))),
          meta_schema: "https://json-schema.org/draft/2020-12/schema",
          format: false,
        )
        errors = plain.validate(JSON.parse(JSON.generate(arguments))).map { |error| error.fetch("error") }
        "Invalid arguments: #{errors.join(", ")}" if errors.any?
      end

      def reachable_object_count(object)
        seen = {}.compare_by_identity
        pending = [object]

        until pending.empty?
          current = pending.pop
          next if seen.key?(current)

          seen[current] = true
          pending.concat(current.instance_variables.map { |name| current.instance_variable_get(name) })
          pending.concat(current.to_a.flatten(1)) if current.is_a?(Hash)
          pending.concat(current.to_a) if current.is_a?(Array) || current.is_a?(Struct)
        end

        seen.size
      end

      def pattern_matches?(pattern, value)
        InputSchema.new(properties: { value: { type: "string", pattern: pattern } }).validate_arguments(value: value)
        true
      rescue InputSchema::ValidationError
        false
      end
    end
  end
end
