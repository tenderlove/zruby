# frozen_string_literal: true

module ZRuby
  module OpenSSL
    VERSION = "4.0.2"
    OPENSSL_VERSION = "OpenSSL 3.4.0 22 Oct 2024"
    OPENSSL_LIBRARY_VERSION = OPENSSL_VERSION
    OPENSSL_VERSION_NUMBER = 0x30400000

    class OpenSSLError < StandardError; end

    #: (untyped) -> String
    def self.__coerce_str val
      return val if val.is_a?(String)
      String.try_convert(val) || raise(TypeError, "no implicit conversion of #{val.class} into String")
    end

    #: (untyped) -> Integer
    def self.__coerce_int val
      return val if val.is_a?(Integer)
      if val.respond_to?(:to_int)
        res = val.to_int
        return res if res.is_a?(Integer)
        raise TypeError, "can't convert #{val.class} to Integer (#{val.class}#to_int gives #{res.class})"
      end
      raise TypeError, "no implicit conversion of #{val.class} into Integer"
    end

    #: (untyped) -> String
    def self.__hex_encode str
      Primitive.rb_openssl_hex_encode(str)
    end

    #: (untyped) -> String
    def self.__base64_encode str
      Primitive.rb_openssl_base64_encode(str)
    end

    #: (untyped) -> String
    def self.__digest_name hash
      if hash.is_a?(Digest)
        hash.name
      elsif hash.is_a?(String)
        hash
      else
        s = String.try_convert(hash)
        raise TypeError, "wrong argument (#{hash.class})! (Expected kind of String or OpenSSL::Digest)" unless s
        s
      end
    end

    #: (untyped, untyped) -> bool
    def fixed_length_secure_compare a, b
      sa = OpenSSL.__coerce_str(a)
      sb = OpenSSL.__coerce_str(b)
      Primitive.rb_openssl_fixed_length_secure_compare(sa, sb)
    end
    module_function :fixed_length_secure_compare

    #: (untyped, untyped) -> bool
    def secure_compare a, b
      sa = OpenSSL.__coerce_str(a)
      sb = OpenSSL.__coerce_str(b)
      ha = Digest.digest("SHA256", sa)
      hb = Digest.digest("SHA256", sb)
      fixed_length_secure_compare(ha, hb) && a == b
    end
    module_function :secure_compare

    #: (String | Symbol) -> Class
    def Digest name
      Digest.const_get(name)
    end
    module_function :Digest

    class Digest
      class DigestError < OpenSSLError; end

      class << self
        #: () -> Digest
        def allocate
          Primitive.rb_openssl_digest_alloc(self)
        end

        #: (*untyped) -> Digest
        def new *args
          obj = allocate
          obj.__send__(:initialize, *args)
          obj
        end

        #: (untyped, untyped) -> String
        def digest name, data
          new(name, data).digest
        end

        #: (untyped, untyped) -> String
        def hexdigest name, data
          new(name, data).hexdigest
        end

        #: (untyped, untyped) -> String
        def base64digest name, data
          new(name, data).base64digest
        end
      end

      #: (untyped, ?untyped) -> void
      def initialize name, data = nil
        alg_name = OpenSSL.__digest_name(name)
        s = data.nil? ? nil : OpenSSL.__coerce_str(data)
        Primitive.rb_openssl_digest_init(self, alg_name, s)
      end

      #: (Digest) -> self
      def initialize_copy orig
        Primitive.rb_openssl_digest_copy(self, orig)
      end

      #: () -> self
      def reset
        Primitive.rb_openssl_digest_reset(self)
      end

      #: (untyped) -> self
      def update data
        s = OpenSSL.__coerce_str(data)
        Primitive.rb_openssl_digest_update(self, s)
      end
      alias << update

      #: (?untyped) -> String
      def digest data = nil
        if data.nil?
          Primitive.rb_openssl_digest_finish(self)
        else
          s = OpenSSL.__coerce_str(data)
          reset
          Primitive.rb_openssl_digest_update(self, s)
          res = Primitive.rb_openssl_digest_finish(self)
          reset
          res
        end
      end

      #: () -> String
      def digest!
        res = Primitive.rb_openssl_digest_finish(self)
        reset
        res
      end

      #: (?untyped) -> String
      def hexdigest data = nil
        OpenSSL.__hex_encode(digest(data))
      end
      alias to_s hexdigest

      #: () -> String
      def hexdigest!
        OpenSSL.__hex_encode(digest!)
      end

      #: (?untyped) -> String
      def base64digest data = nil
        OpenSSL.__base64_encode(digest(data))
      end

      #: () -> String
      def base64digest!
        OpenSSL.__base64_encode(digest!)
      end

      #: () -> String
      def name
        Primitive.rb_openssl_digest_name(self)
      end

      #: () -> Integer
      def digest_length
        Primitive.rb_openssl_digest_length(self)
      end
      alias size digest_length
      alias length digest_length

      #: () -> Integer
      def block_length
        Primitive.rb_openssl_digest_block_length(self)
      end

      #: (untyped) -> bool
      def == other
        if other.is_a?(Digest)
          digest == other.digest
        else
          s = String.try_convert(other)
          return false unless s
          hexdigest == s
        end
      end

      #: () -> String
      def inspect
        "#<#{self.class.name}: #{hexdigest}>"
      end

      class MD5 < Digest
        #: (?untyped) -> void
        def initialize data = nil
          super("MD5", data)
        end

        #: (untyped) -> String
        def self.digest data
          new(data).digest
        end

        #: (untyped) -> String
        def self.hexdigest data
          new(data).hexdigest
        end

        #: (untyped) -> String
        def self.base64digest data
          new(data).base64digest
        end
      end

      class SHA1 < Digest
        #: (?untyped) -> void
        def initialize data = nil
          super("SHA1", data)
        end

        #: (untyped) -> String
        def self.digest data
          new(data).digest
        end

        #: (untyped) -> String
        def self.hexdigest data
          new(data).hexdigest
        end

        #: (untyped) -> String
        def self.base64digest data
          new(data).base64digest
        end
      end

      class SHA224 < Digest
        #: (?untyped) -> void
        def initialize data = nil
          super("SHA224", data)
        end

        #: (untyped) -> String
        def self.digest data
          new(data).digest
        end

        #: (untyped) -> String
        def self.hexdigest data
          new(data).hexdigest
        end

        #: (untyped) -> String
        def self.base64digest data
          new(data).base64digest
        end
      end

      class SHA256 < Digest
        #: (?untyped) -> void
        def initialize data = nil
          super("SHA256", data)
        end

        #: (untyped) -> String
        def self.digest data
          new(data).digest
        end

        #: (untyped) -> String
        def self.hexdigest data
          new(data).hexdigest
        end

        #: (untyped) -> String
        def self.base64digest data
          new(data).base64digest
        end
      end

      class SHA384 < Digest
        #: (?untyped) -> void
        def initialize data = nil
          super("SHA384", data)
        end

        #: (untyped) -> String
        def self.digest data
          new(data).digest
        end

        #: (untyped) -> String
        def self.hexdigest data
          new(data).hexdigest
        end

        #: (untyped) -> String
        def self.base64digest data
          new(data).base64digest
        end
      end

      class SHA512 < Digest
        #: (?untyped) -> void
        def initialize data = nil
          super("SHA512", data)
        end

        #: (untyped) -> String
        def self.digest data
          new(data).digest
        end

        #: (untyped) -> String
        def self.hexdigest data
          new(data).hexdigest
        end

        #: (untyped) -> String
        def self.base64digest data
          new(data).base64digest
        end
      end
    end

    class HMACError < OpenSSLError; end

    class HMAC
      class << self
        #: (untyped, untyped, untyped) -> String
        def digest digest_arg, key, data
          alg_name = OpenSSL.__digest_name(digest_arg)
          k = OpenSSL.__coerce_str(key)
          d = OpenSSL.__coerce_str(data)
          Primitive.rb_openssl_hmac_digest(alg_name, k, d)
        end

        #: (untyped, untyped, untyped) -> String
        def hexdigest digest_arg, key, data
          OpenSSL.__hex_encode(digest(digest_arg, key, data))
        end

        #: (untyped, untyped, untyped) -> String
        def base64digest digest_arg, key, data
          OpenSSL.__base64_encode(digest(digest_arg, key, data))
        end
      end

      #: (untyped, untyped) -> void
      def initialize key, digest_arg
        @key = OpenSSL.__coerce_str(key).b
        @alg_name = OpenSSL.__digest_name(digest_arg)
        Digest.new(@alg_name)
        @data = "".b
      end

      #: (untyped) -> self
      def update data
        @data << OpenSSL.__coerce_str(data).b
        self
      end
      alias << update

      #: () -> self
      def reset
        @data = "".b
        self
      end

      #: () -> String
      def digest
        Primitive.rb_openssl_hmac_digest(@alg_name, @key, @data)
      end

      #: () -> String
      def hexdigest
        OpenSSL.__hex_encode(digest)
      end
      alias to_s hexdigest

      #: () -> String
      def base64digest
        OpenSSL.__base64_encode(digest)
      end

      #: (untyped) -> bool
      def == other
        return false unless other.is_a?(HMAC)
        d1 = digest
        d2 = other.digest
        return false unless d1.bytesize == d2.bytesize
        OpenSSL.fixed_length_secure_compare(d1, d2)
      end
    end

    module KDF
      class KDFError < OpenSSLError; end

      #: (untyped, **untyped) -> String
      def pbkdf2_hmac pass, **opts
        missing = []
        [:salt, :iterations, :length, :hash].each do |k|
          missing << k unless opts.key?(k)
        end
        unless missing.empty?
          kw = missing.size == 1 ? "keyword" : "keywords"
          raise ArgumentError, "missing #{kw}: #{missing.map(&:inspect).join(', ')}"
        end
        opts.each_key do |k|
          unless k == :salt || k == :iterations || k == :length || k == :hash
            raise ArgumentError, "unknown keyword: #{k.inspect}"
          end
        end
        p_str = OpenSSL.__coerce_str(pass)
        s_str = OpenSSL.__coerce_str(opts[:salt])
        iters = OpenSSL.__coerce_int(opts[:iterations])
        len = OpenSSL.__coerce_int(opts[:length])
        alg_name = OpenSSL.__digest_name(opts[:hash])
        Primitive.rb_openssl_kdf_pbkdf2_hmac(p_str, s_str, iters, len, alg_name)
      end
      module_function :pbkdf2_hmac

      #: (untyped, **untyped) -> String
      def scrypt pass, **opts
        missing = []
        [:salt, :N, :r, :p, :length].each do |k|
          missing << k unless opts.key?(k)
        end
        unless missing.empty?
          kw = missing.size == 1 ? "keyword" : "keywords"
          raise ArgumentError, "missing #{kw}: #{missing.map(&:inspect).join(', ')}"
        end
        opts.each_key do |k|
          unless k == :salt || k == :N || k == :r || k == :p || k == :length
            raise ArgumentError, "unknown keyword: #{k.inspect}"
          end
        end
        p_str = OpenSSL.__coerce_str(pass)
        s_str = OpenSSL.__coerce_str(opts[:salt])
        n_int = OpenSSL.__coerce_int(opts[:N])
        r_int = OpenSSL.__coerce_int(opts[:r])
        p_int = OpenSSL.__coerce_int(opts[:p])
        len = OpenSSL.__coerce_int(opts[:length])
        Primitive.rb_openssl_kdf_scrypt(p_str, s_str, n_int, r_int, p_int, len)
      end
      module_function :scrypt
    end

    module PKCS5
      #: (untyped, untyped, untyped, untyped, ?untyped) -> String
      def pbkdf2_hmac pass, salt, iter, keylen, digest = "SHA1"
        KDF.pbkdf2_hmac(pass, salt: salt, iterations: iter, length: keylen, hash: digest)
      end
      module_function :pbkdf2_hmac

      #: (untyped, untyped, untyped, untyped) -> String
      def pbkdf2_hmac_sha1 pass, salt, iter, keylen
        KDF.pbkdf2_hmac(pass, salt: salt, iterations: iter, length: keylen, hash: "SHA1")
      end
      module_function :pbkdf2_hmac_sha1
    end

    module Random
      class RandomError < OpenSSLError; end

      #: (untyped) -> String
      def random_bytes len
        n = OpenSSL.__coerce_int(len)
        Primitive.rb_openssl_random_bytes(n)
      end
      module_function :random_bytes

      #: (untyped) -> String
      def pseudo_bytes len
        random_bytes(len)
      end
      module_function :pseudo_bytes
    end

    class Cipher
      class CipherError < OpenSSLError; end
    end

    module ASN1
      class ASN1Error < OpenSSLError; end

      EOC = 0
      BOOLEAN = 1
      INTEGER = 2
      BIT_STRING = 3
      OCTET_STRING = 4
      NULL = 5
      OBJECT = 6
      OBJECT_DESCRIPTOR = 7
      EXTERNAL = 8
      REAL = 9
      ENUMERATED = 10
      EMBEDDED_PDV = 11
      UTF8STRING = 12
      RELATIVE_OID = 13
      SEQUENCE = 16
      SET = 17
      NUMERICSTRING = 18
      PRINTABLESTRING = 19
      T61STRING = 20
      VIDEOTEXSTRING = 21
      IA5STRING = 22
      UTCTIME = 23
      GENERALIZEDTIME = 24
      GRAPHICSTRING = 25
      ISO64STRING = 26
      GENERALSTRING = 27
      UNIVERSALSTRING = 28
      CHARACTER_STRING = 29
      BMPSTRING = 30
    end

    module X509
      class NameError < OpenSSLError; end

      class Name
        include Comparable

        DEFAULT_OBJECT_TYPE = ASN1::UTF8STRING
        OBJECT_TYPE_TEMPLATE = {
          "C" => ASN1::PRINTABLESTRING,
          "countryName" => ASN1::PRINTABLESTRING,
          "serialNumber" => ASN1::PRINTABLESTRING,
          "dnQualifier" => ASN1::PRINTABLESTRING,
          "DC" => ASN1::IA5STRING,
          "domainComponent" => ASN1::IA5STRING,
          "emailAddress" => ASN1::IA5STRING
        }.tap { |h| h.default = ASN1::UTF8STRING }.freeze

        COMPAT = 0
        RFC2253 = 17892119
        ONELINE = 8520479
        MULTILINE = 44302342

        VALID_OIDS = {
          "C" => true,
          "countryName" => true,
          "ST" => true,
          "stateOrProvinceName" => true,
          "L" => true,
          "localityName" => true,
          "O" => true,
          "organizationName" => true,
          "OU" => true,
          "organizationalUnitName" => true,
          "CN" => true,
          "commonName" => true,
          "DC" => true,
          "domainComponent" => true,
          "emailAddress" => true,
          "serialNumber" => true,
          "dnQualifier" => true,
          " streetAddress" => true,
          "street" => true,
          "title" => true,
          "SN" => true,
          "surname" => true,
          "GN" => true,
          "givenName" => true,
          "initials" => true,
          "pseudonym" => true,
          "generationQualifier" => true,
          "UID" => true,
          "userId" => true
        }.freeze

        class << self
          #: (untyped, ?Hash[String, Integer]) -> Name
          def parse_openssl str, template = OBJECT_TYPE_TEMPLATE
            s = OpenSSL.__coerce_str(str)
            if s.start_with?("/")
              ary = s[1..-1].split("/").map { |i| i.split("=", 2) }
            else
              ary = s.split(",").map { |i| i.strip.split("=", 2) }
            end
            new(ary, template)
          end
          alias parse parse_openssl
        end

        #: (?untyped, ?Hash[String, Integer]) -> void
        def initialize arg = nil, template = OBJECT_TYPE_TEMPLATE
          @entries = []
          return if arg.nil?
          unless arg.is_a?(Array)
            raise TypeError, "wrong argument type #{arg.class} (expected Array)"
          end
          tmpl = template || OBJECT_TYPE_TEMPLATE
          arg.each do |entry|
            raise TypeError, "wrong argument type #{entry.class} (expected Array)" unless entry.is_a?(Array)
            oid, val, type = entry[0], entry[1], entry[2]
            type ||= tmpl[oid] || DEFAULT_OBJECT_TYPE
            add_entry(oid, val, type)
          end
        end

        #: (untyped, untyped, ?Integer?, ?loc: Integer, ?set: Integer) -> self
        def add_entry oid, value, type = nil, loc: -1, set: 0
          oid_s = OpenSSL.__coerce_str(oid)
          val_s = OpenSSL.__coerce_str(value)
          unless VALID_OIDS[oid_s] || /\A\d+(?:\.\d+)+\z/.match?(oid_s)
            raise NameError, "X509_NAME_add_entry_by_txt"
          end
          t = type.nil? ? (OBJECT_TYPE_TEMPLATE[oid_s] || DEFAULT_OBJECT_TYPE) : OpenSSL.__coerce_int(type)
          entry = [oid_s, val_s, t]
          if loc < 0 || loc >= @entries.size
            @entries << entry
          else
            @entries.insert(loc, entry)
          end
          self
        end

        #: () -> Array[Array[untyped]]
        def to_a
          @entries.map { |e| [e[0].dup, e[1].dup, e[2]] }
        end

        #: (?Integer?) -> String
        def to_s format = nil
          if format.nil?
            return "" if @entries.empty?
            @entries.map { |e| "/#{e[0]}=#{e[1]}" }.join
          elsif format == COMPAT
            @entries.map { |e| "#{e[0]}=#{e[1]}" }.join(", ")
          else
            @entries.reverse_each.map { |e| "#{e[0]}=#{e[1]}" }.join(",")
          end
        end

        #: () -> String
        def to_utf8
          to_s(RFC2253).force_encoding(Encoding::UTF_8)
        end

        #: (untyped) -> Integer?
        def cmp other
          return nil unless other.is_a?(Name)
          to_a <=> other.to_a
        end
        alias <=> cmp

        #: (untyped) -> bool
        def eql? other
          return false unless other.is_a?(Name)
          (self <=> other) == 0
        end

        #: () -> String
        def inspect
          "#<#{self.class} #{to_utf8}>"
        end
      end

      class CertificateError < OpenSSLError; end

      class Certificate
        attr_accessor :subject, :issuer, :not_before, :not_after, :version, :serial, :public_key

        #: (?untyped) -> void
        def initialize data = nil
          if data.nil?
            @der = nil
            @subject = Name.new
            @issuer = Name.new
            @not_before = nil
            @not_after = nil
            @version = 2
            @serial = 0
            @public_key = nil
          else
            raw = data.respond_to?(:read) ? data.read : OpenSSL.__coerce_str(data)
            info = Primitive.rb_openssl_x509_cert_parse(raw)
            @der = info[0]
            @subject = Name.new(info[1])
            @issuer = Name.new(info[2])
            @not_before = Time.at(info[3]).utc
            @not_after = Time.at(info[4]).utc
            @version = info[5]
            @serial = 0
            @public_key = nil
          end
        end

        #: () -> String
        def to_der
          raise CertificateError, "not initialized" unless @der
          @der
        end

        #: () -> String
        def to_pem
          b64 = OpenSSL.__base64_encode(to_der)
          lines = b64.scan(/.{1,64}/)
          "-----BEGIN CERTIFICATE-----\n#{lines.join("\n")}\n-----END CERTIFICATE-----\n"
        end
        alias to_s to_pem

        #: (untyped) -> bool
        def == other
          return false unless other.is_a?(Certificate)
          to_der == other.to_der
        rescue CertificateError
          false
        end
      end

      class StoreError < OpenSSLError; end

      class Store
        class << self
          #: () -> Store
          def allocate
            Primitive.rb_openssl_x509_store_alloc(self)
          end

          #: (*untyped) -> Store
          def new *args
            obj = allocate
            obj.__send__(:initialize, *args)
            obj
          end
        end

        #: () -> void
        def initialize
        end

        #: () -> nil
        def set_default_paths
          Primitive.rb_openssl_x509_store_set_default_paths(self)
        end

        #: (untyped) -> self
        def add_file file
          path = if file.respond_to?(:to_path)
            file.to_path
          else
            OpenSSL.__coerce_str(file)
          end
          Primitive.rb_openssl_x509_store_add_file(self, path)
        end

        #: (Certificate) -> self
        def add_cert cert
          raise TypeError, "wrong argument type #{cert.class} (expected OpenSSL::X509::Certificate)" unless cert.is_a?(Certificate)
          Primitive.rb_openssl_x509_store_add_cert(self, cert.to_der)
        end

        #: (Certificate, ?untyped) -> bool
        def verify cert, chain = nil
          raise TypeError, "wrong argument type #{cert.class} (expected OpenSSL::X509::Certificate)" unless cert.is_a?(Certificate)
          Primitive.rb_openssl_x509_store_verify(self, cert.to_der)
        end

        #: () -> Integer
        def error
          Primitive.rb_openssl_x509_store_error(self)
        end

        #: () -> String
        def error_string
          Primitive.rb_openssl_x509_store_error_string(self)
        end
      end

      V_OK = 0
      V_ERR_UNABLE_TO_GET_ISSUER_CERT = 2
      V_ERR_CERT_SIGNATURE_FAILURE = 7
      V_ERR_CERT_NOT_YET_VALID = 9
      V_ERR_CERT_HAS_EXPIRED = 10
      V_ERR_DEPTH_ZERO_SELF_SIGNED_CERT = 18
      V_ERR_SELF_SIGNED_CERT_IN_CHAIN = 19
      V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY = 20
      V_ERR_CERT_UNTRUSTED = 27
      V_ERR_HOSTNAME_MISMATCH = 62
    end

    module SSL
      class SSLError < OpenSSLError; end

      module SocketForwarder
        #: () -> untyped
        def addr
          to_io.addr
        end

        #: () -> untyped
        def peeraddr
          to_io.peeraddr
        end

        #: () -> untyped
        def local_address
          to_io.local_address
        end

        #: () -> untyped
        def remote_address
          to_io.remote_address
        end

        #: (*untyped) -> untyped
        def setsockopt *args
          to_io.setsockopt(*args)
        end

        #: (*untyped) -> untyped
        def getsockopt *args
          to_io.getsockopt(*args)
        end

        #: (*untyped) -> untyped
        def fcntl *args
          to_io.fcntl(*args)
        end

        #: () -> Integer?
        def fileno
          to_io.fileno
        end

        #: () -> bool
        def closed?
          to_io.closed?
        end

        #: (?untyped) -> untyped
        def close_on_exec= value
          to_io.close_on_exec = value
        end

        #: () -> bool
        def close_on_exec?
          to_io.close_on_exec?
        end

        #: (*untyped) -> untyped
        def wait *args
          to_io.wait(*args)
        end

        #: (*untyped) -> untyped
        def wait_readable *args
          to_io.wait_readable(*args)
        end

        #: (*untyped) -> untyped
        def wait_writable *args
          to_io.wait_writable(*args)
        end
      end

      VERIFY_NONE = 0
      VERIFY_PEER = 1
      VERIFY_FAIL_IF_NO_PEER_CERT = 2
      VERIFY_CLIENT_ONCE = 4

      OP_ALL = 0x80000054
      OP_NO_SSLv2 = 0x0
      OP_NO_SSLv3 = 0x02000000
      OP_NO_TLSv1 = 0x04000000
      OP_NO_TLSv1_1 = 0x10000000
      OP_NO_TLSv1_2 = 0x08000000
      OP_NO_TLSv1_3 = 0x20000000
      OP_NO_COMPRESSION = 0x00020000

      SSL2_VERSION = 0x0002
      SSL3_VERSION = 0x0300
      TLS1_VERSION = 0x0301
      TLS1_1_VERSION = 0x0302
      TLS1_2_VERSION = 0x0303
      TLS1_3_VERSION = 0x0304

      class SSLContext
        SESSION_CACHE_OFF = 0
        SESSION_CACHE_CLIENT = 1
        SESSION_CACHE_SERVER = 2
        SESSION_CACHE_BOTH = 3
        SESSION_CACHE_NO_AUTO_CLEAR = 128
        SESSION_CACHE_NO_INTERNAL_LOOKUP = 256
        SESSION_CACHE_NO_INTERNAL_STORE = 512
        SESSION_CACHE_NO_INTERNAL = 768

        DEFAULT_PARAMS = {
          verify_mode: VERIFY_PEER,
          verify_hostname: true,
          options: OP_ALL | OP_NO_SSLv2 | OP_NO_SSLv3 | OP_NO_COMPRESSION
        }.freeze

        attr_accessor :cert_store, :ca_file, :ca_path, :verify_mode, :verify_depth,
                      :verify_callback, :verify_hostname, :cert, :key, :extra_chain_cert,
                      :client_ca, :timeout, :options, :security_level, :alpn_protocols,
                      :alpn_select_cb, :npn_protocols, :npn_select_cb, :session_id_context,
                      :session_cache_mode, :session_new_cb

        #: (?untyped) -> void
        def initialize version = nil
          @verify_mode = VERIFY_NONE
          @verify_hostname = false
          @cert_store = nil
          @ca_file = nil
          @ca_path = nil
          @options = OP_ALL
          @min_version = nil
          @max_version = nil
          @alpn_protocols = nil
          @ciphers = nil
        end

        #: (?Hash[Symbol, untyped]) -> Hash[Symbol, untyped]
        def set_params params = {}
          params = DEFAULT_PARAMS.merge(params)
          params.each do |name, value|
            __send__(:"#{name}=", value)
          end
          unless @cert_store
            @cert_store = X509::Store.new
            @cert_store.set_default_paths
          end
          params
        end

        #: (untyped) -> void
        def min_version= ver
          @min_version = ver
        end

        #: (untyped) -> void
        def max_version= ver
          @max_version = ver
        end

        #: (untyped) -> void
        def ssl_version= ver
          @min_version = ver
          @max_version = ver
        end

        #: (untyped) -> void
        def ciphers= val
          @ciphers = val
        end

        #: () -> untyped
        def ciphers
          @ciphers
        end

        #: () -> bool
        def setup
          true
        end
        alias freeze setup
      end

      class SSLSocket
        include SocketForwarder

        attr_reader :io, :context
        attr_accessor :sync_close, :hostname, :session

        class << self
          #: () -> SSLSocket
          def allocate
            Primitive.rb_openssl_ssl_socket_alloc(self)
          end

          #: (*untyped) -> SSLSocket
          def new *args
            obj = allocate
            obj.__send__(:initialize, *args)
            obj
          end

          #: (String, Integer | String, ?local_host: String?, ?local_port: Integer?, ?context: SSLContext?) ?{ (SSLSocket) -> untyped } -> untyped
          def open remote_host, remote_port, local_host = nil, local_port = nil, context: nil
            sock = ::TCPSocket.open(remote_host, remote_port, local_host, local_port)
            begin
              ctx = context || SSLContext.new.tap(&:set_params)
              ssl = new(sock, ctx)
              ssl.sync_close = true
              ssl.hostname = remote_host
              ssl.connect
            rescue
              sock.close
              raise
            end
            if block_given?
              begin
                yield ssl
              ensure
                ssl.close
              end
            else
              ssl
            end
          end
        end

        #: (untyped, ?SSLContext?) -> void
        def initialize io, context = nil
          @io = io
          @context = context || SSLContext.new
          @sync_close = false
          @hostname = nil
          @rbuf = "".b
          @eof = false
        end

        #: () -> untyped
        def to_io
          @io
        end

        #: () -> self
        def connect
          Primitive.rb_openssl_ssl_socket_connect(
            self,
            @io,
            @hostname,
            @context.verify_mode || VERIFY_NONE,
            @context.cert_store,
            @context.ca_file
          )
        end

        #: (?exception: bool) -> self
        def connect_nonblock exception: true
          connect
        end

        #: (Integer, ?String?, ?exception: bool) -> String?
        def read_nonblock maxlen, outbuf = nil, exception: true
          sysread(maxlen, outbuf)
        rescue EOFError
          raise if exception
          nil
        end

        #: (untyped, ?exception: bool) -> Integer
        def write_nonblock str, exception: true
          syswrite(str)
        end

        #: (?Integer?, ?String?) -> String?
        def sysread length = nil, outbuf = nil
          if length == 0
            if outbuf
              outbuf.clear
              outbuf.force_encoding(Encoding::BINARY)
              return outbuf
            end
            return "".b
          end
          unless @rbuf.empty?
            chunk = length ? @rbuf.byteslice(0, length) : @rbuf
            @rbuf = length && @rbuf.bytesize > length ? @rbuf.byteslice(length, @rbuf.bytesize - length) : "".b
            if outbuf
              outbuf.replace(chunk)
              return outbuf
            end
            return chunk
          end
          raise EOFError, "end of file reached" if @eof
          want = length || 16384
          data = Primitive.rb_openssl_ssl_socket_read(self, @io, want)
          if data.nil?
            @eof = true
            raise EOFError, "end of file reached"
          end
          if outbuf
            outbuf.replace(data)
            return outbuf
          end
          data
        end
        alias readpartial sysread

        #: (?Integer?, ?String?) -> String?
        def read length = nil, outbuf = nil
          if length == 0
            if outbuf
              outbuf.clear
              outbuf.force_encoding(Encoding::BINARY)
              return outbuf
            end
            return "".b
          end
          if length.nil?
            buf = @rbuf
            @rbuf = "".b
            until @eof
              chunk = Primitive.rb_openssl_ssl_socket_read(self, @io, 16384)
              if chunk.nil?
                @eof = true
              else
                buf << chunk
              end
            end
            if outbuf
              outbuf.replace(buf)
              return outbuf
            end
            return buf
          end

          while @rbuf.bytesize < length && !@eof
            chunk = Primitive.rb_openssl_ssl_socket_read(self, @io, length - @rbuf.bytesize)
            if chunk.nil?
              @eof = true
            else
              @rbuf << chunk
            end
          end

          return nil if @rbuf.empty? && @eof

          res = @rbuf.byteslice(0, length)
          @rbuf = @rbuf.bytesize > length ? @rbuf.byteslice(length, @rbuf.bytesize - length) : "".b
          if outbuf
            outbuf.replace(res)
            return outbuf
          end
          res
        end

        #: (?String, ?Integer?) -> String?
        def gets sep = $/, limit = nil
          if sep.is_a?(Integer) && limit.nil?
            limit = sep
            sep = $/
          end
          if sep.nil?
            return read(limit)
          end
          sep_s = OpenSSL.__coerce_str(sep)
          loop do
            idx = @rbuf.index(sep_s)
            if idx
              take_len = idx + sep_s.bytesize
              take_len = limit if limit && limit < take_len
              line = @rbuf.byteslice(0, take_len)
              @rbuf = @rbuf.byteslice(take_len, @rbuf.bytesize - take_len) || "".b
              return line
            end
            if limit && @rbuf.bytesize >= limit
              line = @rbuf.byteslice(0, limit)
              @rbuf = @rbuf.byteslice(limit, @rbuf.bytesize - limit) || "".b
              return line
            end
            break if @eof
            chunk = Primitive.rb_openssl_ssl_socket_read(self, @io, 16384)
            if chunk.nil?
              @eof = true
            else
              @rbuf << chunk
            end
          end
          return nil if @rbuf.empty?
          line = @rbuf
          @rbuf = "".b
          line
        end

        #: () -> bool
        def eof?
          return false unless @rbuf.empty?
          return true if @eof
          chunk = Primitive.rb_openssl_ssl_socket_read(self, @io, 16384)
          if chunk.nil?
            @eof = true
            true
          else
            @rbuf << chunk
            false
          end
        end
        alias eof eof?

        #: (untyped) -> Integer
        def syswrite str
          s = str.is_a?(String) ? str : str.to_s
          Primitive.rb_openssl_ssl_socket_write(self, @io, s)
        end

        #: (*untyped) -> Integer
        def write *strs
          total = 0
          strs.each do |str|
            total += syswrite(str)
          end
          total
        end

        #: (untyped) -> self
        def << str
          syswrite(str)
          self
        end

        #: () -> self
        def flush
          @io.flush if @io.respond_to?(:flush)
          self
        end

        #: () -> nil
        def sysclose
          Primitive.rb_openssl_ssl_socket_close(self, @io)
          @io.close if @sync_close && @io.respond_to?(:close)
          nil
        end
        alias close sysclose

        #: () -> String?
        def ssl_version
          Primitive.rb_openssl_ssl_socket_version(self)
        end

        #: () -> Array[untyped]?
        def cipher
          Primitive.rb_openssl_ssl_socket_cipher(self)
        end

        #: () -> String?
        def alpn_protocol
          nil
        end

        #: (?String?) -> void
        def post_connection_check hostname = nil
          true
        end
      end
    end
  end
end
