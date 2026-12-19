# frozen_string_literal: true

require "json"
require "openssl"

module MCP
  class Server
    # Opt-in protection for the SEP-2322 `requestState` echo. The opaque continuation string leaves the server,
    # sits in the client's hands, and comes back as client-controlled input, so it must be treated like
    # any other untrusted data. Sealing encrypts the state with AES-256-GCM (clients cannot read it) and binds
    # a claims envelope that unsealing verifies fail-closed:
    #
    # - `exp`: a TTL window (re-sealed each round)
    # - `m` / `t`: the originating method and target (tool/prompt name or resource URI)
    # - `a`: a digest of the originating arguments, so the state only resumes the same call with the same inputs
    # - `aud`: an optional audience, so tokens cannot cross servers sharing a key
    # - `p`: a salted digest of the principal the state was issued to, so a state presented by another principal is rejected
    #
    # The principal comes from `bind_principal:`, a callable given `auth_info:` (the verified access token of the request, if any)
    # and `server_context:` (the context the server was built with) that returns a String naming the caller, or nil for a caller
    # without one. The default, `AUTHENTICATED_PRINCIPAL`, names the client, issuer and subject of the access token, the members that
    # own a task, and binds nothing on a request without one. A server that authenticates its callers some other way passes its own
    # callable; `bind_principal: nil` turns the binding off. A state sealed with a principal is only unsealed for the same principal,
    # and one sealed without is only unsealed for a caller without one. A callable that raises, or returns anything else, rejects the request.
    #
    # Pass an instance via `Server.new(request_state_security:)` and the seal/unseal happens transparently;
    # handlers keep reading plaintext through `server_context.request_state`. Without it, the state crosses
    # the wire exactly as the handler wrote it (the author's responsibility, matching the Python SDK's low-level Server).
    # The key must be shared across workers in multi-process
    #
    # deployments; a per-process random key makes retries that land on another worker fail with an invalid-state error,
    # forcing clients to restart the flow.
    #
    # The token format is `v1.<base64url(iv || ciphertext || tag)>`, with the version prefix bound as GCM associated data,
    # following the Python SDK's `AESGCMRequestStateCodec`.
    class RequestStateSecurity
      class InvalidStateError < StandardError; end

      # Raised when `bind_principal:` raises or returns something other than a String or nil. The request is refused
      # either way: sealing or unsealing a state for a principal that could not be named would bind it to nobody.
      class PrincipalBindingError < StandardError; end

      VERSION_PREFIX = "v1."
      KEY_BYTES = 32
      IV_BYTES = 12
      TAG_BYTES = 16
      DEFAULT_TTL = 300
      PRINCIPAL_SALT_BYTES = 8
      PRINCIPAL_TAG_BYTES = 16
      PRINCIPAL_LABEL = "mcp/request-state/principal:"
      PRINCIPAL_MEMBERS = [:client_id, :issuer, :subject].freeze

      # The default `bind_principal:`: the client, issuer and subject of the verified access token, following
      # the Python SDK's `authenticated_principal`. Two users of one OAuth client are distinct principals whenever
      # the token verifier supplies a subject, and the binding degrades to the remaining members when it does not.
      # Returns nil, binding nothing, only for a request that carries no access token.
      #
      # A member is read only when `auth_info` has it, and is taken as the bytes of its text (`to_s`), so a custom
      # `auth_info` without one of the three readers, or a member that is not valid UTF-8, still names a principal.
      # Each text is prefixed with its length, so members with different texts never read alike. A token that names
      # neither a client nor a subject shares its principal with every other such token of the issuer, and is still
      # told apart from a request without a token.
      #
      # An `auth_info` with none of the three readers, a Hash for instance, most likely carries an identity this default
      # cannot see. It raises, which refuses the request, instead of giving all such callers one principal.
      AUTHENTICATED_PRINCIPAL = ->(auth_info:, **) do
        next if auth_info.nil?

        readers = PRINCIPAL_MEMBERS.select { |member| auth_info.respond_to?(member) }
        if readers.empty?
          raise ArgumentError, "auth_info (#{auth_info.class}) has none of client_id, issuer and subject; pass bind_principal:"
        end

        PRINCIPAL_MEMBERS.map do |member|
          text = auth_info.public_send(member).to_s.b if readers.include?(member)
          text.nil? || text.empty? ? "-".b : "#{text.bytesize}:".b + text
        end.join
      end

      def initialize(key:, ttl: DEFAULT_TTL, audience: nil, bind_principal: AUTHENTICATED_PRINCIPAL)
        unless key.is_a?(String) && key.bytesize == KEY_BYTES
          raise ArgumentError, "key must be a #{KEY_BYTES}-byte String"
        end
        unless ttl.is_a?(Numeric) && ttl.finite? && ttl.positive?
          raise ArgumentError, "ttl must be a positive, finite number of seconds"
        end

        @key = key.dup.force_encoding(Encoding::BINARY).freeze
        @ttl = ttl
        @audience = audience

        unless bind_principal.nil? || bind_principal.respond_to?(:call)
          raise ArgumentError, "bind_principal must respond to call or be nil"
        end

        @bind_principal = bind_principal
      end

      # The principal a state of this request is bound to: what `bind_principal:` returns for it, or nil when there is
      # no `bind_principal:`. Raises `PrincipalBindingError` when the callable raises or returns something other than a String or nil.
      def principal_for(auth_info:, server_context:)
        return if @bind_principal.nil?

        principal = begin
          @bind_principal.call(auth_info: auth_info, server_context: server_context)
        rescue StandardError
          raise PrincipalBindingError, "bind_principal raised"
        end
        return principal if principal.nil? || principal.is_a?(String)

        raise PrincipalBindingError, "bind_principal returned #{principal.class}, expected String or nil"
      end

      # The default `inspect` would print the `key:`, with which anyone can seal a state this server accepts.
      def inspect
        "#<#{self.class.name} ttl=#{@ttl.inspect} audience=#{@audience.inspect}>"
      end

      # Seals a plaintext state into an opaque token bound to the originating request.
      def seal(state, method:, target:, arguments_digest:, principal: nil)
        raise ArgumentError, "principal must be a String or nil" unless principal.nil? || principal.is_a?(String)

        claims = {
          v: 1,
          # Whole seconds, as `verify!` requires: an `Integer` TTL keeps its exact value, a fractional one ends within the second it falls in.
          exp: (Time.now + @ttl).to_i,
          m: method,
          t: target,
          a: arguments_digest,
          aud: @audience,
          p: principal && principal_claim(principal),
          s: state,
        }.compact

        cipher = OpenSSL::Cipher.new("aes-256-gcm").encrypt
        cipher.key = @key
        iv = cipher.random_iv
        cipher.auth_data = VERSION_PREFIX
        ciphertext = cipher.update(JSON.generate(claims)) + cipher.final

        VERSION_PREFIX + base64url_encode(iv + ciphertext + cipher.auth_tag)
      end

      # Unseals a client-echoed token and verifies every claim, failing closed with
      # `InvalidStateError` on tampering, expiry, or a claims mismatch.
      def unseal(sealed, method:, target:, arguments_digest:, principal: nil)
        unless sealed.is_a?(String) && sealed.start_with?(VERSION_PREFIX)
          raise InvalidStateError, "malformed token"
        end

        blob = base64url_decode(sealed.delete_prefix(VERSION_PREFIX))
        raise InvalidStateError, "malformed token" if blob.bytesize < IV_BYTES + TAG_BYTES

        iv = blob.byteslice(0, IV_BYTES)
        tag = blob.byteslice(-TAG_BYTES, TAG_BYTES)
        ciphertext = blob.byteslice(IV_BYTES, blob.bytesize - IV_BYTES - TAG_BYTES)

        cipher = OpenSSL::Cipher.new("aes-256-gcm").decrypt
        cipher.key = @key
        cipher.iv = iv
        cipher.auth_tag = tag
        cipher.auth_data = VERSION_PREFIX
        plaintext = begin
          cipher.update(ciphertext) + cipher.final
        rescue OpenSSL::Cipher::CipherError
          raise InvalidStateError, "authentication failed"
        end

        claims = begin
          JSON.parse(plaintext, symbolize_names: true)
        rescue JSON::ParserError
          raise InvalidStateError, "malformed claims"
        end

        verify!(claims, method: method, target: target, arguments_digest: arguments_digest, principal: principal)
        claims[:s]
      end

      private

      def verify!(claims, method:, target:, arguments_digest:, principal:)
        raise InvalidStateError, "unsupported version" unless claims[:v] == 1
        raise InvalidStateError, "expired" unless claims[:exp].is_a?(Integer) && Time.now.to_i <= claims[:exp]
        raise InvalidStateError, "method mismatch" unless claims[:m] == method
        raise InvalidStateError, "target mismatch" unless claims[:t] == target
        raise InvalidStateError, "arguments mismatch" unless claims[:a] == arguments_digest
        raise InvalidStateError, "audience mismatch" unless claims[:aud] == @audience
        # A state sealed for a principal presented by a caller without one, and the reverse, is a mismatch too.
        raise InvalidStateError, "principal mismatch" unless claims[:p].nil? == principal.nil?
        raise InvalidStateError, "principal mismatch" unless principal.nil? || principal_matches?(claims[:p], principal)
        raise InvalidStateError, "missing state" unless claims[:s].is_a?(String)
      end

      # The claim holds a salted digest, not the principal: a state is as long whatever names its caller, and a principal
      # that is itself a credential (an API key, say) is not copied into every token.
      def principal_claim(principal)
        salt = OpenSSL::Random.random_bytes(PRINCIPAL_SALT_BYTES)

        base64url_encode(salt + principal_tag(salt, principal))
      end

      def principal_matches?(claim, principal)
        return false unless claim.is_a?(String) && principal.is_a?(String)

        raw = base64url_decode(claim)
        return false unless raw.bytesize == PRINCIPAL_SALT_BYTES + PRINCIPAL_TAG_BYTES

        expected = principal_tag(raw.byteslice(0, PRINCIPAL_SALT_BYTES), principal)
        # `OpenSSL.fixed_length_secure_compare` is not available on Ruby 2.7, the minimum supported version.
        difference = 0
        raw.byteslice(PRINCIPAL_SALT_BYTES, PRINCIPAL_TAG_BYTES).bytes.zip(expected.bytes) { |x, y| difference |= x ^ y }
        difference.zero?
      rescue InvalidStateError
        false
      end

      def principal_tag(salt, principal)
        OpenSSL::Digest::SHA256.digest(PRINCIPAL_LABEL.b + salt + principal.b).byteslice(0, PRINCIPAL_TAG_BYTES)
      end

      def base64url_encode(data)
        [data].pack("m0").tr("+/", "-_").delete("=")
      end

      def base64url_decode(encoded)
        padded = encoded.tr("-_", "+/")
        padded += "=" * ((4 - padded.length % 4) % 4)
        padded.unpack1("m0")
      rescue ArgumentError
        raise InvalidStateError, "malformed token"
      end
    end
  end
end
