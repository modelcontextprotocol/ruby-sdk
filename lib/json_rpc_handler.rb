# frozen_string_literal: true

require "json"

module JsonRpcHandler
  class Version
    V1_0 = "1.0"
    V2_0 = "2.0"
  end

  class ErrorCode
    INVALID_REQUEST = -32600
    METHOD_NOT_FOUND = -32601
    INVALID_PARAMS = -32602
    INTERNAL_ERROR = -32603
    PARSE_ERROR = -32700
  end

  DEFAULT_ALLOWED_ID_CHARACTERS = /\A[a-zA-Z0-9_-]+\z/.freeze

  # The largest number of messages one batch may hold, the same as in the TypeScript SDK. Each message can get
  # a response of its own, a malformed one included, so a longer batch is refused as a whole with a single error.
  MAX_BATCH_LENGTH = 100

  # Sentinel return value from a handler. When a handler returns this,
  # `process_request` emits no JSON-RPC response for the request,
  # matching the notification-style semantics (id is ignored).
  NO_RESPONSE = Object.new.freeze

  extend self

  def handle(request, id_validation_pattern: DEFAULT_ALLOWED_ID_CHARACTERS, &method_finder)
    if request.is_a?(Array)
      return error_response(id: :unknown_id, id_validation_pattern: id_validation_pattern, error: {
        code: ErrorCode::INVALID_REQUEST,
        message: "Invalid Request",
        data: "Request is an empty array",
      }) if request.empty?

      return error_response(id: :unknown_id, id_validation_pattern: id_validation_pattern, error: {
        code: ErrorCode::INVALID_REQUEST,
        message: "Invalid Request",
        data: "Batch exceeds the maximum of #{MAX_BATCH_LENGTH} messages",
      }) if request.size > MAX_BATCH_LENGTH

      # Handle batch requests
      responses = request.map { |req| process_request(req, id_validation_pattern: id_validation_pattern, &method_finder) }.compact

      # A single item is hoisted out of the array
      return responses.first if responses.one?

      # An empty array yields nil
      responses if responses.any?
    elsif request.is_a?(Hash)
      # Handle single request
      process_request(request, id_validation_pattern: id_validation_pattern, &method_finder)
    else
      error_response(id: :unknown_id, id_validation_pattern: id_validation_pattern, error: {
        code: ErrorCode::INVALID_REQUEST,
        message: "Invalid Request",
        data: "Request must be an array or a hash",
      })
    end
  end

  # `on_generate_error`, when given, is called with the `JSON::GeneratorError` of a response that cannot be generated,
  # before that response is replaced with Internal error.
  def handle_json(request_json, id_validation_pattern: DEFAULT_ALLOWED_ID_CHARACTERS, on_generate_error: nil, &method_finder)
    begin
      begin
        request = JSON.parse(request_json, symbolize_names: true)
      rescue JSON::ParserError, EncodingError
        # `symbolize_names` raises `EncodingError` for a key that is not valid UTF-8, a parse error as well.
        # Rescued around the parse only, so an error raised while handling keeps its own classification.
        return error_response(id: :unknown_id, id_validation_pattern: id_validation_pattern, error: {
          code: ErrorCode::PARSE_ERROR,
          message: "Parse error",
          data: "Invalid JSON",
        }).to_json
      end

      response = handle(request, id_validation_pattern: id_validation_pattern, &method_finder)
    rescue StandardError
      # Last-resort guard so an unexpected handling error returns a JSON-RPC error
      # instead of escaping to the transport loop.
      response = error_response(id: :unknown_id, id_validation_pattern: id_validation_pattern, error: {
        code: ErrorCode::INTERNAL_ERROR,
        message: "Internal error",
      })
    end

    begin
      response&.to_json
    rescue JSON::GeneratorError => e
      on_generate_error&.call(e)
      encodable_response(response, id_validation_pattern: id_validation_pattern).to_json
    end
  end

  # `response` with each part JSON cannot generate replaced with Internal error. A batch is replaced item by item,
  # so the other items keep their results.
  def encodable_response(response, id_validation_pattern: nil)
    return response.map { |item| encodable_response(item, id_validation_pattern: id_validation_pattern) } if response.is_a?(Array)

    response.to_json
    response
  rescue JSON::GeneratorError
    internal_error_for(response, id_validation_pattern: id_validation_pattern)
  end

  # The error answering a request whose response cannot be generated: a result or an error holding a string that
  # is not valid UTF-8, typically one the request carried and the SDK or a handler repeated, such as a tool name
  # in its Tool not found error. It carries the request id when the response has one, which was validated before
  # the method ran.
  def internal_error_for(response, id_validation_pattern: nil)
    id = response[:id] if response.is_a?(Hash)
    error_response(id: id.nil? ? :unknown_id : id, id_validation_pattern: id_validation_pattern, error: {
      code: ErrorCode::INTERNAL_ERROR,
      message: "Internal error",
    })
  end

  def process_request(request, id_validation_pattern:, &method_finder)
    # A batch element can be any JSON value; a non-object element cannot carry an id or a method,
    # so reject it before the `request[:id]` access below.
    unless request.is_a?(Hash)
      return error_response(id: :unknown_id, id_validation_pattern: id_validation_pattern, error: {
        code: ErrorCode::INVALID_REQUEST,
        message: "Invalid Request",
        data: "Request must be an object",
      })
    end

    id = request[:id]

    error = if !valid_version?(request[:jsonrpc])
      "JSON-RPC version must be 2.0"
    elsif request.key?(:id) && id.nil?
      # JSON-RPC 2.0 allows a null id; MCP rules it out: a request carries a string or an integer id,
      # and a notification carries no id member at all. Refused rather than run as a notification,
      # since a sender that wrote an id meant to be answered.
      "Request ID must not be null"
    elsif oversized_integer_id?(id)
      "Request ID must be an integer of at most #{MAX_INTEGER_ID_BITS} bits"
    elsif !valid_id?(id, id_validation_pattern)
      if id_validation_pattern
        "Request ID must be a string matching the validation pattern, or an integer"
      else
        "Request ID must be a string or an integer"
      end
    elsif !valid_method_name?(request[:method])
      'Method name must be a string and not start with "rpc."'
    end

    # Per JSON-RPC 2.0 (Response object, `id`), the error response must carry
    # the same id as the request when the id could be detected. `error_response`
    # leaves the id out for ids that fail validation, and the `:unknown_id` sentinel
    # keeps a response (without an id) being emitted when the request carried no id at all.
    return error_response(id: id.nil? ? :unknown_id : id, id_validation_pattern: id_validation_pattern, error: {
      code: ErrorCode::INVALID_REQUEST,
      message: "Invalid Request",
      data: error,
    }) if error

    method_name = request[:method]
    params = request[:params]

    unless valid_params?(params)
      return error_response(id: id, id_validation_pattern: id_validation_pattern, error: {
        code: ErrorCode::INVALID_PARAMS,
        message: "Invalid params",
        data: "Method parameters must be an array or an object or null",
      })
    end

    begin
      method = method_finder.call(method_name, id)

      if method.nil?
        return error_response(id: id, id_validation_pattern: id_validation_pattern, error: {
          code: ErrorCode::METHOD_NOT_FOUND,
          message: "Method not found",
          data: method_name,
        })
      end

      result = method.call(params)
      return if result.equal?(NO_RESPONSE)

      success_response(id: id, result: result)
    rescue MCP::Server::RequestHandlerError => e
      handle_request_error(e, id, id_validation_pattern)
    rescue StandardError
      # The exception message is deliberately not echoed into `data`: it can carry
      # internals that must not reach untrusted clients (CWE-209).
      error_response(id: id, id_validation_pattern: id_validation_pattern, error: {
        code: ErrorCode::INTERNAL_ERROR,
        message: "Internal error",
      })
    end
  end

  def handle_request_error(error, id, id_validation_pattern)
    if error.respond_to?(:error_code) && error.error_code
      code = error.error_code
      message = error.message
    else
      error_type = error.respond_to?(:error_type) ? error.error_type : nil

      code, message = case error_type
      when :invalid_request then [ErrorCode::INVALID_REQUEST, "Invalid Request"]
      when :invalid_params then [ErrorCode::INVALID_PARAMS, "Invalid params"]
      when :parse_error then [ErrorCode::PARSE_ERROR, "Parse error"]
      when :internal_error then [ErrorCode::INTERNAL_ERROR, "Internal error"]
      else [ErrorCode::INTERNAL_ERROR, "Internal error"]
      end
    end

    data = error.respond_to?(:error_data) && error.error_data ? error.error_data : error.message

    error_response(id: id, id_validation_pattern: id_validation_pattern, error: {
      code: code,
      message: printable_text(message),
      data: printable_data(data),
    })
  end

  # The text of a request handler error often quotes what the client sent, such as the name of a tool that does not exist,
  # and the parser passes bytes that are not valid UTF-8 through. Generating the response from such a text raises,
  # which would replace the error and its code with Internal error. Those bytes are replaced with U+FFFD; a valid UTF-8 text,
  # and `data` that is not a String, come through unchanged. A text in another encoding is transcoded.
  # A binary one has no characters to transcode, and Ruby has no converter for some encodings, such as UTF-7;
  # those are read as UTF-8, so that this never raises in place of the error it is writing.
  def printable_text(value)
    return value unless value.is_a?(String)
    return value if value.encoding == Encoding::UTF_8 && value.valid_encoding?

    unless value.encoding == Encoding::UTF_8 || value.encoding == Encoding::BINARY
      begin
        return value.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      rescue EncodingError
        # Falls through to the bytes read as UTF-8.
      end
    end

    value.dup.force_encoding(Encoding::UTF_8).scrub
  end

  # `data` can quote the request as well, inside a structure: `ResourceNotFoundError` carries `{ uri: <uri> }`.
  # The texts in it, String keys included, get the treatment of `printable_text`; anything else comes through unchanged.
  # A key that is not a String is written as its text, so it is left as it is.
  #
  # A `data` in which a Hash or Array holds itself, or that nests deeper than `MAX_PRINTABLE_DATA_DEPTH`, cannot be written
  # and comes through unchanged as a whole: the generator refuses it at once, as it would have without this,
  # and following it here could take far longer than that. In one that can be written, a Hash or Array is converted once,
  # however many times it is held; `converted` maps each to its copy.
  def printable_data(value, converted = nil)
    case value
    when String
      printable_text(value)
    when Hash, Array
      if converted.nil?
        return value unless nests_within?(value, MAX_PRINTABLE_DATA_DEPTH)

        converted = {}.compare_by_identity
      end

      converted[value] ||= if value.is_a?(Hash)
        value.to_h { |key, member| [key.is_a?(String) ? printable_text(key) : key, printable_data(member, converted)] }
      else
        value.map { |member| printable_data(member, converted) }
      end
    else
      value
    end
  end

  # Whether the Hashes and Arrays that `container` holds through its values and members, itself included, nest
  # at most `limit` deep and never hold themselves. One pass, without recursion: a Hash or Array is entered once
  # however many times it is held, and `depths` keeps how deep the nesting goes below each, or `:open` while it is
  # being looked into. Meeting one that is `:open` closes a cycle.
  def nests_within?(container, limit)
    depths = {}.compare_by_identity
    depths[container] = :open
    # Each entry: a Hash or Array, those it holds that are still to be looked at, and how deep it nests as far as is known.
    path = [[container, containers_in(container), 1]]

    until path.empty?
      entry = path.last
      inner = entry[1].pop

      if inner.nil?
        return false if entry[2] > limit

        depths[entry[0]] = entry[2]
        path.pop
        path.last[2] = [path.last[2], entry[2] + 1].max unless path.empty?
      elsif depths[inner] == :open
        return false
      elsif depths.key?(inner)
        entry[2] = [entry[2], depths[inner] + 1].max
      else
        depths[inner] = :open
        path << [inner, containers_in(inner), 1]
      end
    end

    true
  end

  def containers_in(container)
    (container.is_a?(Hash) ? container.values : container).select { |member| member.is_a?(Hash) || member.is_a?(Array) }
  end

  # `JSON.generate` writes 100 levels by default, and `data` already sits two levels down in a response,
  # so nothing that can be written nests deeper than this.
  MAX_PRINTABLE_DATA_DEPTH = 100
  private_constant :MAX_PRINTABLE_DATA_DEPTH

  def valid_version?(version)
    version == Version::V2_0
  end

  # An integer id is written back into the response, and writing an integer out in decimal takes time that grows
  # faster than its length: one of a few million digits, which fits in a request body, costs a minute of CPU.
  # 128 bits leaves room for any counter and for a UUID carried as a number.
  MAX_INTEGER_ID_BITS = 128

  def oversized_integer_id?(id)
    id.is_a?(Integer) && id.bit_length > MAX_INTEGER_ID_BITS
  end

  def valid_id?(id, pattern = nil)
    return true if id.nil?
    return !oversized_integer_id?(id) if id.is_a?(Integer)
    # A string that is not valid in its encoding cannot be written into the response,
    # and matching a pattern against it raises, so it is refused before the method runs.
    return false unless id.is_a?(String) && id.valid_encoding?

    pattern ? id.match?(pattern) : true
  end

  def valid_method_name?(method)
    method.is_a?(String) && method.valid_encoding? && !method.start_with?("rpc.")
  end

  def valid_params?(params)
    params.nil? || params.is_a?(Array) || params.is_a?(Hash)
  end

  def success_response(id:, result:)
    {
      jsonrpc: Version::V2_0,
      id: id,
      result: result,
    } unless id.nil?
  end

  # An error response for a request whose id could not be read carries no `id` member: JSON-RPC 2.0 puts
  # a null there, but the MCP schema allows only a string or an integer, and the Streamable HTTP transport
  # specification describes such a body as an error response that has no id.
  def error_response(id:, id_validation_pattern:, error:)
    return if id.nil?

    response = { jsonrpc: Version::V2_0 }
    response[:id] = id if valid_id?(id, id_validation_pattern)
    response[:error] = error.compact
    response
  end
end
