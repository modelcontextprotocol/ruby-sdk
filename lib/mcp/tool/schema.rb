# frozen_string_literal: true

require "digest"
require "json_schemer"
require "regexp_parser"

module MCP
  class Tool
    class Schema
      # JSON Schema 2020-12 matches `pattern`, `patternProperties` and `propertyNames` as ECMA-262 regular
      # expressions (as Ajv does, with the `u` flag), but json_schemer compiles them with Ruby's meaning,
      # where `^` and `$` also match at a line break. Only the expressions whose meaning differs are rewritten,
      # in place, so the rest of the pattern compiles as written.
      #
      # Onigmo refuses `\z` inside a lookbehind, so a `$` there keeps Ruby's meaning unless the lookbehind holds
      # only that `$` and is neither quantified nor nested in another lookbehind. `\xHH` escapes above 0x7F,
      # backreferences to unset groups, and syntax json_schemer's check accepts but ECMA-262 refuses with the `u` flag
      # (such as `[a[b]c]` or `a{,3}`) also keep Ruby's meaning.
      module EcmaPattern
        DOT = "[^\n\r\u2028\u2029]"
        WHITESPACE = "\t\n\v\f\r\uFEFF\\p{Zs}\u2028\u2029"
        SPACE = "[#{WHITESPACE}]"
        NON_SPACE = "[^#{WHITESPACE}]"
        LOOKBEHIND = Regexp::Expression::Assertion::Lookbehind
        NEGATIVE_LOOKBEHIND = Regexp::Expression::Assertion::NegativeLookbehind
        # Seconds one match may take where the application has set no `Regexp.timeout`. Ruby 3.1 and earlier have no such limit.
        TIMEOUT = 1.0

        class << self
          def to_regexp(pattern)
            return compile(pattern) unless pattern.is_a?(String)

            source = String.new(pattern, encoding: Encoding::UTF_8)
            tree = begin
              Regexp::Parser.parse(source)
            rescue StandardError => e
              # regexp_parser 2.0 has no common error class. A pattern Onigmo refuses raises Onigmo's error as before;
              # one it accepts but the parser cannot read is refused, not matched with Ruby's meaning.
              Regexp.new(source)
              raise RegexpError, "#{e.message}: /#{source}/"
            end
            edits_for(tree).sort_by { |start, _length, _text| -start }.each do |start, length, text|
              source[start, length] = text
            end
            compile(source)
          end

          private

          # An expression without a timeout of its own follows `Regexp.timeout` at each match.
          def compile(source)
            return Regexp.new(source) if !Regexp.respond_to?(:timeout) || Regexp.timeout

            Regexp.new(source, timeout: TIMEOUT)
          end

          # `traverse` rather than `Expression#parent`, which regexp_parser 2.0 to 2.5 lack.
          # Offsets are in characters, and `base_length` leaves a quantifier after the replaced token in place.
          def edits_for(tree)
            edits = []
            lookbehind_depth = 0
            tree.traverse do |event, expression, _index|
              if lookbehind?(expression)
                if event == :enter && lookbehind_depth.zero? && end_anchor_only?(expression)
                  text = expression.is_a?(LOOKBEHIND) ? '\z' : '(?!\z)'
                  edits << [expression.starts_at, expression.base_length, text]
                end
                lookbehind_depth += 1 if event == :enter
                lookbehind_depth -= 1 if event == :exit
                next
              end
              next unless event == :visit

              text = replacement(expression, lookbehind_depth)
              edits << [expression.starts_at, expression.base_length, text] if text
            end
            edits
          end

          def lookbehind?(expression)
            expression.is_a?(LOOKBEHIND) || expression.is_a?(NEGATIVE_LOOKBEHIND)
          end

          # `(?<=$)` and `(?<!$)` are end-of-input assertions in ECMA-262, so they are replaced whole.
          # A quantified lookbehind is not valid with the `u` flag, so it is left alone.
          def end_anchor_only?(lookbehind)
            return false if lookbehind.quantified? || lookbehind.expressions.size != 1

            anchor = lookbehind.expressions.first
            anchor.type == :anchor && anchor.token == :eol && !anchor.quantified?
          end

          def replacement(expression, lookbehind_depth)
            case [expression.type, expression.token]
            when [:anchor, :bol]
              '\A'
            when [:anchor, :eol]
              '\z' if lookbehind_depth.zero?
            when [:meta, :dot]
              DOT
            when [:type, :space]
              SPACE
            when [:type, :nonspace]
              NON_SPACE
            when [:anchor, :word_boundary]
              '(?a:\b)'
            when [:anchor, :nonword_boundary]
              '(?a:\B)'
            end
          end
        end
      end
      private_constant :EcmaPattern

      # json_schemer validates the target of a reference each time it is reached, and keywords such as `anyOf` and
      # `properties` go through all of their subschemas after one of them has failed. A schema that refers to itself from
      # two alternatives therefore doubles the work with each level of the value. Within one validation, the result for
      # a target at one place of the value is used again.
      module ReusedReference
        RESULTS = :@mcp_reused_reference_results

        # The results are kept on the context, which json_schemer creates for one `validate` call.
        def validate(instance, instance_location, keyword_location, context)
          entries = ReusedReference.entries(context, instance_location, ref_schema, instance)
          anchor = dynamic_anchor if respond_to?(:dynamic_anchor)
          anchor = :recursive if respond_to?(:recursive_anchor) && recursive_anchor
          key = [anchor, *ReusedReference.scope(context)]
          entries.fetch(key) { entries[key] = super }
        end

        class << self
          def entries(context, instance_location, target, instance)
            results = context.instance_variable_get(RESULTS) if context.instance_variable_defined?(RESULTS)
            results ||= context.instance_variable_set(RESULTS, {}.compare_by_identity)
            targets = results[instance_location] ||= {}.compare_by_identity
            instances = targets[target] ||= {}.compare_by_identity
            instances[instance] ||= {}
          end

          # Of the path that led here, a `$dynamicRef` reads only the resources entered so far, in order.
          def scope(context)
            context.dynamic_scope.map { |entered| entered.base_uri.object_id }.uniq
          end

          def adopt(reference)
            reference.extend(self) if !reference.is_a?(self) && ADOPTED.any? { |keyword| reference.is_a?(keyword) }
          end
        end

        # The reference keywords of the dialects that a subschema can declare with `$schema`.
        ADOPTED = [
          JSONSchemer::Draft202012::Vocab::Core::Ref,
          JSONSchemer::Draft202012::Vocab::Core::DynamicRef,
          JSONSchemer::Draft201909::Vocab::Core::RecursiveRef,
        ].freeze

        class Ref < JSONSchemer::Draft202012::Vocab::Core::Ref
          include ReusedReference
        end

        class DynamicRef < JSONSchemer::Draft202012::Vocab::Core::DynamicRef
          include ReusedReference
        end

        # A copy of the 2020-12 meta schema of json_schemer that builds the two keywords above, so that a schema compiled
        # with it has them and no other user of json_schemer does.
        META_SCHEMA = JSONSchemer.draft202012.dup.tap do |meta_schema|
          meta_schema.keywords = meta_schema.keywords.merge("$ref" => Ref, "$dynamicRef" => DynamicRef)
        end
      end
      private_constant :ReusedReference

      module ContentAnnotation
        KEYWORDS = [
          JSONSchemer::Draft202012::Vocab::Content::ContentEncoding,
          JSONSchemer::Draft202012::Vocab::Content::ContentMediaType,
          JSONSchemer::Draft202012::Vocab::Content::ContentSchema,
        ].freeze

        def validate(instance, instance_location, keyword_location, _context)
          result(instance, instance_location, keyword_location, true)
        end

        class << self
          def adopt(keyword)
            keyword.extend(self) if KEYWORDS.any? { |content| keyword.is_a?(content) }
          end
        end
      end
      private_constant :ContentAnnotation

      # json_schemer writes the value out in decimal to divide it, which is slow for an integer of millions of digits
      # on a Ruby built without GMP. The addition converts a Float divisor the way the division in json_schemer does,
      # except under a `BigDecimal.limit`, which the two do not follow alike in every version of bigdecimal.
      module IntegerMultiple
        ZERO = BigDecimal(0)

        def validate(instance, instance_location, keyword_location, _context)
          return super unless instance.is_a?(Integer) && BigDecimal.limit.zero?

          result(instance, instance_location, keyword_location, instance.modulo((ZERO + value).to_r).zero?)
        end

        class << self
          def adopt(keyword)
            keyword.extend(self) if keyword.is_a?(JSONSchemer::Draft202012::Vocab::Validation::MultipleOf)
          end
        end
      end
      private_constant :IntegerMultiple

      # Metaschema validation depends only on schema content, so a given schema
      # never needs to be validated more than once. Caching the result lets repeated
      # (e.g. dynamically rebuilt) schemas skip the costly traversal.
      class ValidationCache
        DEFAULT_MAX_SIZE = 1000

        def initialize(max_size: DEFAULT_MAX_SIZE)
          @max_size = max_size
          @entries = {}
          @mutex = Mutex.new
        end

        def validated?(key)
          @mutex.synchronize { @entries.key?(key) }
        end

        def store(key)
          @mutex.synchronize do
            @entries.delete(key)
            @entries[key] = true
            @entries.shift while @entries.size > @max_size
          end
        end

        def clear
          @mutex.synchronize { @entries.clear }
        end
      end
      VALIDATION_CACHE = ValidationCache.new

      # JSON Schema 2020-12 is the default dialect for MCP schema definitions per MCP 2025-11-25 (SEP-1613),
      # and SEP-2106 requires tool schemas to conform to the full 2020-12 vocabulary. Both emission and
      # runtime validation use this dialect. Because MCP mandates 2020-12, the SDK validates against it
      # regardless of any `$schema` a document embeds; for compliant schemas this is the same dialect
      # the Python SDK's `jsonschema.validate` resolves to.
      JSON_SCHEMA_2020_12_URI = "https://json-schema.org/draft/2020-12/schema"

      # Resource bounds for schema compilation, mirroring the TypeScript SDK's schema bounds (SEP-2106):
      # schemas may use the full JSON Schema 2020-12 vocabulary including composition keywords and `$ref`,
      # so adversarial documents must be rejected before they can cause excessive validation cost.
      # Only same-document references (starting with `#`) are accepted, so schema handling can never trigger network
      # or file access.
      MAX_SCHEMA_DEPTH = 64
      MAX_SUBSCHEMA_COUNT = 10_000

      # Bounds on what a failed validation reports. There is an error for every value that does not match, and each repeats
      # the whole path of its value, so the text would otherwise grow with both the number of values and the length of the keys.
      MAX_REPORTED_ERRORS = 10
      MAX_REPORTED_ERROR_LENGTH = 1_000
      TRUNCATION_MARK = "... (truncated)"
      PATTERN_TIMEOUT_ERRORS = defined?(Regexp::TimeoutError) ? [Regexp::TimeoutError].freeze : [].freeze

      # Reference keywords whose targets the SDK refuses to dereference. Both `$ref` and `$dynamicRef` may carry
      # an absolute URI under JSON Schema 2020-12, so a non-same-document value is an external reference.
      REFERENCE_KEYWORDS = [:"$ref", :"$dynamicRef"].freeze

      def initialize(schema = {})
        @schema = JSON.parse(JSON.dump(schema), symbolize_names: true)
        apply_default_root_type!
        validate_schema_bounds!
        validate_schema!
      end

      def ==(other)
        other.is_a?(self.class) && @schema == other.instance_variable_get(:@schema)
      end

      def to_h
        return @schema if @schema.key?(:"$schema")

        { "$schema": JSON_SCHEMA_2020_12_URI }.merge(@schema)
      end

      private

      # Root-type defaulting hook. The base class preserves the historical behavior of defaulting the root
      # to an object schema; `OutputSchema` overrides this because SEP-2106 allows any root schema there.
      def apply_default_root_type!
        @schema[:type] ||= "object"
      end

      # Enforces `MAX_SCHEMA_DEPTH` / `MAX_SUBSCHEMA_COUNT` and the same-document reference rule over
      # the whole schema document.
      def validate_schema_bounds!
        subschema_count = 0
        stack = [[@schema, 1]]

        until stack.empty?
          node, depth = stack.pop
          if depth > MAX_SCHEMA_DEPTH
            raise ArgumentError,
              "Invalid JSON Schema: nesting exceeds the maximum depth of #{MAX_SCHEMA_DEPTH}."
          end

          case node
          when Hash
            subschema_count += 1
            if subschema_count > MAX_SUBSCHEMA_COUNT
              raise ArgumentError,
                "Invalid JSON Schema: document exceeds the maximum of #{MAX_SUBSCHEMA_COUNT} subschema objects."
            end

            REFERENCE_KEYWORDS.each do |keyword|
              ref = node[keyword]
              next unless ref.is_a?(String) && !ref.start_with?("#")

              raise ArgumentError,
                "Invalid JSON Schema: only same-document #{keyword} (starting with '#') is supported, got #{ref.inspect}."
            end

            node.each_value { |child| stack << [child, depth + 1] }
          when Array
            node.each { |child| stack << [child, depth + 1] }
          end
        end
      end

      def stringify(obj)
        case obj
        when Hash
          obj.each_with_object({}) { |(k, v), h| h[k.to_s] = stringify(v) }
        when Array
          obj.map { |v| stringify(v) }
        when Symbol
          obj.to_s
        else
          obj
        end
      end

      # Lazily built so a cache hit in `validate_schema!` avoids the schemer construction cost.
      # Memoized per Schema instance because schema content is fixed at construction,
      # so the compiled schemer is reusable across many `fully_validate` calls.
      #
      # Validated against the JSON Schema 2020-12 metaschema per SEP-2106, so `$defs`/`$ref` and
      # the rest of the 2020-12 vocabulary resolve natively.
      #
      # `format: false` preserves the legacy behavior of the previous `json-schema` based implementation,
      # which did not enforce `format` keywords. `RegexpError` from a malformed `pattern` is re-raised as
      # `ArgumentError` so callers see the same exception class they used to.
      #
      # json_schemer caches its built-in resolvers but not a custom one, and resolves `patternProperties` keys on
      # every validation, so the resolver is wrapped in `CachedResolver`.
      def schemer
        @schemer ||= compiled_schema.tap { |compiled| resolve_references(compiled) }
      end

      def compiled_schema
        JSONSchemer.schema(
          stringify(schema_for_validation),
          meta_schema: ReusedReference::META_SCHEMA,
          format: false,
          regexp_resolver: JSONSchemer::CachedResolver.new { |pattern| EcmaPattern.to_regexp(pattern) },
        )
      rescue RegexpError => e
        raise ArgumentError, "Invalid JSON Schema: #{e.message}"
      end

      # json_schemer resolves a reference when the first value reaches it, and compiles a target that is not
      # under a schema keyword only then, which can add a `$dynamicAnchor` in the middle of a validation.
      #
      # A reference by anchor waits until the pointers have been followed, since the anchor can be in a target
      # that is compiled on the way.
      def resolve_references(compiled)
        seen = {}.compare_by_identity
        pending = [compiled]
        by_anchor = []
        until pending.empty? && by_anchor.empty?
          node = pending.empty? ? resolved_target(by_anchor.shift) : pending.pop
          case node
          when JSONSchemer::Schema, JSONSchemer::Keyword
            next if seen.key?(node)

            seen[node] = true
            ContentAnnotation.adopt(node)
            IntegerMultiple.adopt(node)
            if node.respond_to?(:ref_schema)
              ReusedReference.adopt(node)
              by_anchor?(node) ? by_anchor << node : pending << resolved_target(node)
            end
            pending << node.parsed
            pending << node.meta_schema if node.is_a?(JSONSchemer::Schema) && node.meta_schema.root.equal?(compiled)
            raise ArgumentError, "Invalid JSON Schema: the OpenAPI dialects are not supported." if openapi_dialect?(node)
          when Hash
            pending.concat(node.values)
          when Array
            pending.concat(node)
          end
        end
      end

      def by_anchor?(reference)
        reference.value.is_a?(String) && reference.value != "#" && !reference.value.start_with?("#/")
      end

      # json_schemer's `allOf` and `discriminator` of these dialects keep state on the compiled keywords,
      # and `discriminator` resolves its target only while a value is validated.
      def openapi_dialect?(node)
        node.is_a?(JSONSchemer::Schema) && node.meta_schema.keywords.key?("discriminator")
      end

      def resolved_target(reference)
        target = reference.ref_schema
        raise TypeError unless target.value.is_a?(Hash) || target.value == true || target.value == false

        reference.dynamic_anchor if reference.respond_to?(:dynamic_anchor)
        reference.recursive_anchor if reference.respond_to?(:recursive_anchor)
        target
      # Whatever json_schemer raises while it looks for the target or compiles it, down to a stack that a dialect
      # naming itself overflows.
      rescue StandardError, SystemStackError
        raise ArgumentError, "Invalid JSON Schema: the reference #{reference.value.inspect} does not lead to a valid schema."
      end

      def fully_validate(data)
        # On a copy, since json_schemer keeps every keyword path it walks on the schema that `validate` is called on,
        # and a schema that refers to itself has no end of them. The compiled keywords are shared with the copy.
        errors = schemer.dup.validate(stringify(data)).first(MAX_REPORTED_ERRORS + 1)
        messages = errors.first(MAX_REPORTED_ERRORS).map { |validation_error| truncate_error(validation_error.fetch("error")) }
        messages << "further errors omitted" if errors.size > MAX_REPORTED_ERRORS
        messages
      rescue *PATTERN_TIMEOUT_ERRORS
        ["the value took too long to match a pattern of the schema"]
      end

      def truncate_error(message)
        return message if message.length <= MAX_REPORTED_ERROR_LENGTH

        "#{message[0, MAX_REPORTED_ERROR_LENGTH - TRUNCATION_MARK.length]}#{TRUNCATION_MARK}"
      end

      def validate_schema!
        target = schema_for_validation

        # `max_nesting: false` because normalization uses `JSON.dump` (no nesting limit),
        # so the default `JSON.generate` limit would raise on a deeply nested schema that
        # the initializer already accepted.
        key = Digest::SHA256.hexdigest(JSON.generate(target, max_nesting: false))
        return if VALIDATION_CACHE.validated?(key)

        compiled = compiled_schema
        errors = compiled.validate_schema.map { |validation_error| validation_error.fetch("error") }
        if errors.any?
          raise ArgumentError, "Invalid JSON Schema: #{errors.join(", ")}"
        end

        resolve_references(compiled)
        @schemer = compiled
        VALIDATION_CACHE.store(key)
      end

      # Strip the top-level `$schema` before validation so the SDK always validates against
      # the 2020-12 metaschema (SEP-2106) regardless of any dialect URI a caller embedded in the document.
      def schema_for_validation
        return @schema unless @schema.key?(:"$schema")

        copy = @schema.dup
        copy.delete(:"$schema")
        copy
      end
    end
  end
end
