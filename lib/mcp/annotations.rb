# frozen_string_literal: true

module MCP
  class Annotations
    SUPPORTED_AUDIENCES = ["user", "assistant"].freeze

    attr_reader :audience, :priority, :last_modified

    class << self
      # What a resource, a resource template or content is given as its annotations: `nil` or an `Annotations`,
      # kept as it is, or a Hash, which becomes one. A Hash may spell `lastModified` as the wire does, and its keys
      # may be Strings. Anything else, and a Hash that `new` would not take, raises `ArgumentError`.
      #
      # @api private
      def from(value)
        return value if value.nil? || value.is_a?(Annotations)
        raise ArgumentError, "annotations must be an MCP::Annotations or a Hash (got #{value.class})." unless value.is_a?(Hash)

        attributes = {}
        value.each do |key, attribute|
          unless key.is_a?(Symbol) || key.is_a?(String)
            raise ArgumentError, "An annotations key must be a Symbol or a String (got #{key.inspect})."
          end

          name = key.to_sym == :lastModified ? :last_modified : key.to_sym
          raise ArgumentError, "annotations give #{name} more than once." if attributes.key?(name)

          attributes[name] = attribute
        end

        new(**attributes)
      end
    end

    def initialize(audience: nil, priority: nil, last_modified: nil)
      if audience && !(audience.is_a?(Array) && audience.all? { |role| SUPPORTED_AUDIENCES.include?(role) })
        raise ArgumentError, 'The value of audience must be an array of "user" or "assistant".'
      end

      # A number JSON can carry: other numerics either cannot be compared (Complex, NaN) or are not written as one (Rational).
      # Matched by class, so that no method is called on a value before it is known to be a number.
      priority_in_range = case priority
      when nil
        true
      when Integer, Float
        priority.finite? && priority.between?(0, 1)
      else
        false
      end

      raise ArgumentError, "The value of priority must be between 0 and 1." unless priority_in_range

      @audience = audience
      @priority = priority
      @last_modified = last_modified
    end

    def to_h
      {
        audience: audience,
        priority: priority,
        lastModified: last_modified,
      }.compact
    end
  end
end
