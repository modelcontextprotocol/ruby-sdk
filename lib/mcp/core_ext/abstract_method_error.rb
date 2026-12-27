# frozen_string_literal: true

# Ruby 4.1 has `AbstractMethodError` for a method that a subclass is to implement.
# A Ruby before it gets the class here, with the superclass it has in Ruby 4.1,
# so that an application names one class on every Ruby.
unless defined?(AbstractMethodError)
  class AbstractMethodError < ScriptError; end
end
