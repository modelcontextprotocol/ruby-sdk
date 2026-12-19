# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    class RequestStateSecurityTest < ActiveSupport::TestCase
      include ActiveSupport::Testing::TimeHelpers

      KEY = ("k" * 32).freeze

      test "validates constructor arguments" do
        assert_raises(ArgumentError) { RequestStateSecurity.new(key: "short") }
        assert_raises(ArgumentError) { RequestStateSecurity.new(key: KEY, ttl: 0) }
      end

      test "does not print its key in inspect" do
        refute_includes(RequestStateSecurity.new(key: KEY).inspect, KEY)
      end

      test "rejects a ttl that is not finite" do
        assert_raises(ArgumentError) { RequestStateSecurity.new(key: KEY, ttl: Float::INFINITY) }
        assert_raises(ArgumentError) { RequestStateSecurity.new(key: KEY, ttl: Float::NAN) }
      end

      test "unseals a token sealed with a fractional ttl until it expires" do
        [30.5, 60.0, Rational(5, 2)].each do |ttl|
          security = RequestStateSecurity.new(key: KEY, ttl: ttl)
          sealed = security.seal("state", method: "tools/call", target: "t", arguments_digest: "d")

          assert_equal "state", security.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d")

          travel ttl + 2 do
            assert_raises(RequestStateSecurity::InvalidStateError) do
              security.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d")
            end
          end
        end
      end

      test "seals and unseals a state bound to the originating request" do
        security = RequestStateSecurity.new(key: KEY, audience: "my_server")
        sealed = security.seal("plain-state", method: "tools/call", target: "my_tool", arguments_digest: "digest")

        assert sealed.start_with?("v1.")
        refute_includes sealed, "plain-state"
        assert_equal "plain-state",
          security.unseal(sealed, method: "tools/call", target: "my_tool", arguments_digest: "digest")
      end

      test "rejects expired tokens" do
        security = RequestStateSecurity.new(key: KEY, ttl: 60)
        sealed = security.seal("state", method: "tools/call", target: "t", arguments_digest: "d")

        travel 120 do
          assert_raises(RequestStateSecurity::InvalidStateError) do
            security.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d")
          end
        end
      end

      test "rejects claims mismatches fail-closed" do
        security = RequestStateSecurity.new(key: KEY, audience: "my_server")
        sealed = security.seal("state", method: "tools/call", target: "my_tool", arguments_digest: "digest")

        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(sealed, method: "prompts/get", target: "my_tool", arguments_digest: "digest")
        end
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(sealed, method: "tools/call", target: "other_tool", arguments_digest: "digest")
        end
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(sealed, method: "tools/call", target: "my_tool", arguments_digest: "other")
        end

        other_audience = RequestStateSecurity.new(key: KEY, audience: "other_server")
        assert_raises(RequestStateSecurity::InvalidStateError) do
          other_audience.unseal(sealed, method: "tools/call", target: "my_tool", arguments_digest: "digest")
        end
      end

      test "rejects tampered and malformed tokens" do
        security = RequestStateSecurity.new(key: KEY)
        sealed = security.seal("state", method: "tools/call", target: "t", arguments_digest: "d")

        tampered = sealed.dup
        tampered[-1] = tampered[-1] == "A" ? "B" : "A"
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(tampered, method: "tools/call", target: "t", arguments_digest: "d")
        end

        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal("not-a-token", method: "tools/call", target: "t", arguments_digest: "d")
        end
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal("v1.!!!", method: "tools/call", target: "t", arguments_digest: "d")
        end
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(nil, method: "tools/call", target: "t", arguments_digest: "d")
        end
      end

      test "rejects tokens sealed under a different key" do
        sealed = RequestStateSecurity.new(key: KEY)
          .seal("state", method: "tools/call", target: "t", arguments_digest: "d")
        other = RequestStateSecurity.new(key: "x" * 32)

        assert_raises(RequestStateSecurity::InvalidStateError) do
          other.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d")
        end
      end

      test "binds a token to the principal it was sealed for" do
        security = RequestStateSecurity.new(key: KEY)
        sealed = security.seal("state", method: "tools/call", target: "t", arguments_digest: "d", principal: "alice")

        assert_equal "state",
          security.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d", principal: "alice")
        refute_includes sealed, "alice"

        error = assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d", principal: "bob")
        end
        assert_equal "principal mismatch", error.message
      end

      test "rejects a token whose principal binding differs in presence from the caller's" do
        security = RequestStateSecurity.new(key: KEY)
        bound = security.seal("state", method: "tools/call", target: "t", arguments_digest: "d", principal: "alice")
        unbound = security.seal("state", method: "tools/call", target: "t", arguments_digest: "d")

        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(bound, method: "tools/call", target: "t", arguments_digest: "d")
        end
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(unbound, method: "tools/call", target: "t", arguments_digest: "d", principal: "alice")
        end
        assert_equal "state", security.unseal(unbound, method: "tools/call", target: "t", arguments_digest: "d")
      end

      test "treats an empty principal as a principal" do
        security = RequestStateSecurity.new(key: KEY)
        sealed = security.seal("state", method: "tools/call", target: "t", arguments_digest: "d", principal: "")

        assert_equal "state", security.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d", principal: "")
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d")
        end
      end

      test "rejects a principal that is not a String when sealing or unsealing" do
        security = RequestStateSecurity.new(key: KEY)
        sealed = security.seal("state", method: "tools/call", target: "t", arguments_digest: "d", principal: "42")

        assert_raises(ArgumentError) do
          security.seal("state", method: "tools/call", target: "t", arguments_digest: "d", principal: 42)
        end
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(sealed, method: "tools/call", target: "t", arguments_digest: "d", principal: 42)
        end
      end

      test "seals each principal claim under a fresh salt" do
        security = RequestStateSecurity.new(key: KEY)
        claims = Array.new(2) { security.send(:principal_claim, "alice") }

        refute_equal claims.first, claims.last
        claims.each { |claim| assert security.send(:principal_matches?, claim, "alice") }
        refute security.send(:principal_matches?, claims.first, "bob")
        refute security.send(:principal_matches?, "not base64!", "alice")
        refute security.send(:principal_matches?, 42, "alice")
      end

      test "derives the default principal from the verified access token" do
        security = RequestStateSecurity.new(key: KEY)
        alice = OAuth::AccessToken.new(token: "a", client_id: "app", issuer: "https://as.example", subject: "alice")
        bob = OAuth::AccessToken.new(token: "b", client_id: "app", issuer: "https://as.example", subject: "bob")
        other_issuer = OAuth::AccessToken.new(token: "c", client_id: "app", issuer: "https://other.example", subject: "alice")

        assert_nil security.principal_for(auth_info: nil, server_context: nil)
        assert_equal security.principal_for(auth_info: alice, server_context: nil),
          security.principal_for(auth_info: alice.dup, server_context: { ignored: true })
        refute_equal security.principal_for(auth_info: alice, server_context: nil),
          security.principal_for(auth_info: bob, server_context: nil)
        refute_equal security.principal_for(auth_info: alice, server_context: nil),
          security.principal_for(auth_info: other_issuer, server_context: nil)
        refute_includes security.principal_for(auth_info: alice, server_context: nil), "token"
      end

      test "keeps the members of the default principal apart" do
        security = RequestStateSecurity.new(key: KEY)
        one = OAuth::AccessToken.new(token: "a", client_id: "a,b", subject: "c")
        other = OAuth::AccessToken.new(token: "a", client_id: "a", subject: "b,c")

        refute_equal security.principal_for(auth_info: one, server_context: nil),
          security.principal_for(auth_info: other, server_context: nil)
      end

      test "keeps a member of the default principal apart from the same value in another member" do
        security = RequestStateSecurity.new(key: KEY)
        client_only = OAuth::AccessToken.new(token: "a", client_id: "alice")
        subject_only = OAuth::AccessToken.new(token: "a", subject: "alice")
        with_dash = OAuth::AccessToken.new(token: "a", client_id: "-", subject: "alice")

        principals = [client_only, subject_only, with_dash].map { |token| security.principal_for(auth_info: token, server_context: nil) }

        assert_equal 3, principals.uniq.size
      end

      test "tells an access token that names neither a client nor a subject apart from a request without a token" do
        security = RequestStateSecurity.new(key: KEY)
        principal = ->(**members) { security.principal_for(auth_info: OAuth::AccessToken.new(token: "a", **members), server_context: nil) }
        nameless = principal.call
        issuer_only = principal.call(issuer: "https://as.example")

        assert_kind_of String, nameless
        refute_equal nameless, issuer_only
        refute_equal issuer_only, principal.call(issuer: "https://other.example")
        assert_equal issuer_only, principal.call(client_id: "", issuer: "https://as.example", subject: "")

        token = security.seal("state", method: "tools/call", target: "tool", arguments_digest: "digest", principal: issuer_only)

        assert_equal "state", security.unseal(token, method: "tools/call", target: "tool", arguments_digest: "digest", principal: issuer_only)
        [nil, nameless, principal.call(issuer: "https://other.example")].each do |other|
          assert_raises(RequestStateSecurity::InvalidStateError) do
            security.unseal(token, method: "tools/call", target: "tool", arguments_digest: "digest", principal: other)
          end
        end
      end

      test "derives the default principal from an auth_info that lacks some of the three readers" do
        security = RequestStateSecurity.new(key: KEY)
        subject_only = Struct.new(:subject)

        alice = security.principal_for(auth_info: subject_only.new("alice"), server_context: nil)

        assert_kind_of String, alice
        refute_equal alice, security.principal_for(auth_info: subject_only.new("bob"), server_context: nil)
      end

      test "refuses an auth_info that has none of the three readers instead of giving its callers one principal" do
        security = RequestStateSecurity.new(key: KEY)

        [Object.new, { client_id: "app", subject: "alice" }, "alice"].each do |auth_info|
          assert_raises(RequestStateSecurity::PrincipalBindingError, auth_info.inspect) do
            security.principal_for(auth_info: auth_info, server_context: nil)
          end
        end

        custom = RequestStateSecurity.new(key: KEY, bind_principal: ->(auth_info:, **) { auth_info[:subject] })

        assert_equal "alice", custom.principal_for(auth_info: { client_id: "app", subject: "alice" }, server_context: nil)
      end

      test "derives the default principal from members that are not valid UTF-8 or not Strings" do
        security = RequestStateSecurity.new(key: KEY)
        invalid = OAuth::AccessToken.new(token: "a", client_id: "app", subject: "al\xFFice")
        other_invalid = OAuth::AccessToken.new(token: "a", client_id: "app", subject: "al\xFEice")
        numeric = OAuth::AccessToken.new(token: "a", client_id: "app", subject: 42)
        principal = security.principal_for(auth_info: invalid, server_context: nil)

        refute_equal principal, security.principal_for(auth_info: other_invalid, server_context: nil)
        assert_equal(
          security.principal_for(auth_info: OAuth::AccessToken.new(token: "a", client_id: "app", subject: "42"), server_context: nil),
          security.principal_for(auth_info: numeric, server_context: nil)
        )

        token = security.seal("state", method: "tools/call", target: "tool", arguments_digest: "digest", principal: principal)

        assert_equal "state", security.unseal(token, method: "tools/call", target: "tool", arguments_digest: "digest", principal: principal)
      end

      test "derives the principal from a custom bind_principal callable" do
        security = RequestStateSecurity.new(
          key: KEY,
          bind_principal: ->(auth_info:, server_context:) { "#{auth_info}/#{server_context[:tenant]}" },
        )

        assert_equal "key-1/acme", security.principal_for(auth_info: "key-1", server_context: { tenant: "acme" })
      end

      test "binds no principal when bind_principal is nil" do
        security = RequestStateSecurity.new(key: KEY, bind_principal: nil)
        token = OAuth::AccessToken.new(token: "a", subject: "alice")

        assert_nil security.principal_for(auth_info: token, server_context: nil)
      end

      test "fails closed when bind_principal raises or returns something other than a String or nil" do
        raising = RequestStateSecurity.new(key: KEY, bind_principal: ->(**) { raise "boom" })
        wrong_type = RequestStateSecurity.new(key: KEY, bind_principal: ->(**) { 42 })

        error = assert_raises(RequestStateSecurity::PrincipalBindingError) do
          raising.principal_for(auth_info: nil, server_context: nil)
        end
        assert_equal "boom", error.cause.message
        assert_raises(RequestStateSecurity::PrincipalBindingError) do
          wrong_type.principal_for(auth_info: nil, server_context: nil)
        end
      end

      test "rejects a bind_principal that is not callable" do
        assert_raises(ArgumentError) { RequestStateSecurity.new(key: KEY, bind_principal: "alice") }
      end

      test "unseals a token sealed before principal binding existed for a caller without a principal" do
        security = RequestStateSecurity.new(key: KEY)
        legacy = legacy_seal(KEY, { v: 1, exp: Time.now.to_i + 60, m: "tools/call", t: "t", a: "d", s: "state" })

        assert_equal "state", security.unseal(legacy, method: "tools/call", target: "t", arguments_digest: "d")
        assert_raises(RequestStateSecurity::InvalidStateError) do
          security.unseal(legacy, method: "tools/call", target: "t", arguments_digest: "d", principal: "alice")
        end
      end

      private

      # The token the releases without principal binding sealed: the same format, with no `p` claim.
      def legacy_seal(key, claims)
        cipher = OpenSSL::Cipher.new("aes-256-gcm").encrypt
        cipher.key = key
        iv = cipher.random_iv
        cipher.auth_data = "v1."
        ciphertext = cipher.update(JSON.generate(claims)) + cipher.final

        "v1." + [iv + ciphertext + cipher.auth_tag].pack("m0").tr("+/", "-_").delete("=")
      end
    end
  end
end
