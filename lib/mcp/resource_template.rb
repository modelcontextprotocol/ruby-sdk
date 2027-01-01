# frozen_string_literal: true

require_relative "core_ext/abstract_method_error"

module MCP
  class ResourceTemplate
    class << self
      NOT_SET = Object.new

      # A `..` segment or a NUL, plain or percent-encoded, in the UTF-8 bytes of a URI.
      TRAVERSAL = %r{(?:\A|[/\\:]|%2f|%5c|%3a)(?:\.|%2e){2}(?:[/\\?#]|%2f|%5c|%3f|%23|\z)|\0|%00}in.freeze
      private_constant :TRAVERSAL

      # Variable names are restricted to identifiers, so RFC 6570 operator expressions (e.g. `{?query}`)
      # stay literal and never match.
      VARIABLE_PATTERN = /\{([A-Za-z_]\w*)\}/.freeze

      # What RFC 6570 Section 3.1 percent-encodes in the literal text of a template: every character that is neither reserved
      # nor unreserved in a URI. `%` stays, since it may start text that is already encoded, and so do the braces of
      # an expression this class does not support.
      ENCODED_IN_LITERALS = %r{[^A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%\{\}]}.freeze
      private_constant :ENCODED_IN_LITERALS

      attr_reader :uri_template_value
      attr_reader :title_value
      attr_reader :description_value
      attr_reader :icons_value
      attr_reader :mime_type_value
      attr_reader :annotations_value
      attr_reader :meta_value

      def contents(server_context: nil, **params)
        raise AbstractMethodError, "Subclasses must implement contents"
      end

      def to_h
        {
          uriTemplate: uri_template_value,
          name: name_value,
          title: title_value,
          description: description_value,
          icons: icons_value&.then { |icons| icons.empty? ? nil : icons.map(&:to_h) },
          mimeType: mime_type_value,
          annotations: annotations_value&.to_h,
          _meta: meta_value,
        }.compact
      end

      def inherited(subclass)
        super
        subclass.instance_variable_set(:@uri_template_value, nil)
        subclass.instance_variable_set(:@uri_template_parts, nil)
        subclass.instance_variable_set(:@name_value, nil)
        subclass.instance_variable_set(:@title_value, nil)
        subclass.instance_variable_set(:@description_value, nil)
        subclass.instance_variable_set(:@icons_value, nil)
        subclass.instance_variable_set(:@mime_type_value, nil)
        subclass.instance_variable_set(:@annotations_value, nil)
        subclass.instance_variable_set(:@meta_value, nil)
      end

      def uri_template(value = NOT_SET)
        if value == NOT_SET
          @uri_template_value
        else
          @uri_template_parts = nil
          @uri_template_value = value
        end
      end

      def resource_template_name(value = NOT_SET)
        if value == NOT_SET
          name_value
        else
          @name_value = value
        end
      end

      def name_value
        @name_value || (name.nil? ? nil : StringUtils.handle_from_class_name(name))
      end

      def title(value = NOT_SET)
        if value == NOT_SET
          @title_value
        else
          @title_value = value
        end
      end

      def description(value = NOT_SET)
        if value == NOT_SET
          @description_value
        else
          @description_value = value
        end
      end

      def icons(value = NOT_SET)
        if value == NOT_SET
          @icons_value
        else
          @icons_value = Icon.from_list(value)
        end
      end

      def mime_type(value = NOT_SET)
        if value == NOT_SET
          @mime_type_value
        else
          @mime_type_value = value
        end
      end

      def annotations(value = NOT_SET)
        if value == NOT_SET
          @annotations_value
        else
          @annotations_value = Annotations.from(value)
        end
      end

      def meta(value = NOT_SET)
        if value == NOT_SET
          @meta_value
        else
          @meta_value = value
        end
      end

      # Matches a concrete URI against the template's simple RFC 6570 level-1 `{var}` expressions.
      # Returns a symbol-keyed Hash of variable values, or `nil` if the URI does not match.
      # Variables match one or more characters excluding `/`, and values are not percent-decoded.
      # A URI that holds a `..` segment or a NUL, plain or percent-encoded, matches nothing.
      # The literal text of the template is matched as it is written, then in its percent-encoded form.
      #
      # Any other match is the one the pattern `\A` + literals with `(?<var>[^/]+)` for each variable + `\z` finds, each variable
      # taking as much as it can from left to right, but it is computed without a backtracking search. Two variables in
      # one path segment, as in `{name}.{ext}`, leave that search many ways to split a long run of the separator, and on
      # Ruby before 3.2, whose engine does not memoize, a `resources/read` for such a URI kept the whole process busy
      # for seconds to minutes. Here a literal that holds a `/` can sit in one place only, since no variable holds one,
      # and inside a run of variables between two such places taking the last occurrence of each separator from
      # the right gives the same split, so the cost is linear in the length of the URI.
      def match_uri(uri)
        parts = uri_template_parts
        # A URI that is not a String, or not valid in its encoding, names no resource; the pattern raised on those.
        return unless parts && uri.is_a?(String) && uri.valid_encoding?

        spellings, names = parts
        values = nil
        spellings.each { |literals| values ||= variable_values(uri, literals, names) }
        return if values.nil? || path_traversal?(uri)

        names.zip(values).to_h
      end

      def define(uri_template: nil, name: nil, title: nil, description: nil, icons: [], mime_type: nil, annotations: nil, meta: nil, &block)
        Class.new(self) do
          uri_template uri_template
          resource_template_name name
          title title
          description description
          icons icons
          mime_type mime_type
          self.annotations(annotations) if annotations
          meta meta
          define_singleton_method(:contents, &block) if block
        end
      end

      private

      def variable_values(uri, literals, names)
        return unless uri.start_with?(literals.first)

        values = []
        position = literals.first.length
        first = 0

        while first < names.size
          last = first
          last += 1 while last < names.size - 1 && !literals[last + 1].include?("/")

          run_end, position_after = variable_run_bounds(uri, position, literals[last + 1])
          return unless run_end

          last.downto(first + 1) do |index|
            separator = literals[index]
            latest = run_end - 1 - separator.length
            found = latest > position ? uri.rindex(separator, latest) : nil
            return unless found && found > position

            values[index] = uri[(found + separator.length)...run_end]
            run_end = found
          end
          values[first] = uri[position...run_end]

          first = last + 1
          position = position_after
        end

        values if position == uri.length
      end

      # The whole URI is looked at, since two values, or a literal and a value, can make up a `..` segment.
      # The bytes are those of UTF-8, in which no byte of a longer character is a separator.
      def path_traversal?(uri)
        TRAVERSAL.match?(utf8_bytes(uri))
      end

      def utf8_bytes(uri)
        uri.encode(Encoding::UTF_8).b
      rescue EncodingError
        uri.b
      end

      # The template as `[spellings, names]`: the literal texts around the variables, one more than there are variables,
      # as they are written and, when that differs, percent-encoded; and the variable names as symbols.
      def uri_template_parts
        return if uri_template.nil?

        @uri_template_parts ||= begin
          # Literals and names alternate, starting and ending with a literal; an empty template splits into nothing.
          pieces = uri_template.split(VARIABLE_PATTERN, -1)
          pieces = [""] if pieces.empty?
          pairs = pieces.each_slice(2).to_a

          literals = pairs.map(&:first)
          spellings = [literals, percent_encoded(literals)].compact.uniq

          [spellings, pairs.map { |_literal, name| name }.compact.map(&:to_sym)]
        end
      end

      def percent_encoded(literals)
        literals.map do |literal|
          literal.encode(Encoding::UTF_8).gsub(ENCODED_IN_LITERALS) do |character|
            character.bytes.map { |byte| Kernel.format("%%%02X", byte) }.join
          end
        end
      rescue EncodingError
        nil
      end

      # Where a run of variables that starts at `position` ends, and where the literal closing it ends,
      # as `[run_end, position_after]`; `nil` when the closing literal is not there or the run would be empty.
      # A closing literal that holds a `/` starts where the first `/` of the rest of the URI puts it, since nothing in
      # the run holds one. The literal that closes the last run of a template may hold none, and then it is
      # the end of the URI, with no `/` left in the run.
      def variable_run_bounds(uri, position, closing)
        slash = closing.index("/")
        if slash
          first_slash = uri.index("/", position)
          return unless first_slash

          run_end = first_slash - slash
          return unless run_end > position && uri[run_end, closing.length] == closing

          [run_end, run_end + closing.length]
        else
          run_end = uri.length - closing.length
          return unless run_end > position && uri.end_with?(closing) && !uri[position...run_end].include?("/")

          [run_end, uri.length]
        end
      end
    end

    attr_reader :uri_template, :name, :title, :description, :icons, :mime_type, :annotations, :meta

    def initialize(uri_template:, name:, title: nil, description: nil, icons: [], mime_type: nil, annotations: nil, meta: nil)
      @uri_template = uri_template
      @name = name
      @title = title
      @description = description
      @icons = Icon.from_list(icons)
      @mime_type = mime_type
      @annotations = Annotations.from(annotations)
      @meta = meta
    end

    def to_h
      {
        uriTemplate: uri_template,
        name: name,
        title: title,
        description: description,
        icons: icons&.then { |icons| icons.empty? ? nil : icons.map(&:to_h) },
        mimeType: mime_type,
        annotations: annotations&.to_h,
        _meta: meta,
      }.compact
    end
  end
end
