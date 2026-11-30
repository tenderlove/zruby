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
    end
  end
end
