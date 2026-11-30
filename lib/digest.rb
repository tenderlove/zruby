# frozen_string_literal: true

module Digest
  class Class
    def self.file name, *args
      new(*args).file(name)
    end

    def self.base64digest str, *args
      ZRuby::OpenSSL.__base64_encode(digest(str, *args))
    end
  end

  module Instance
    def file name
      File.open(name, "rb") do |f|
        buf = +""
        while f.read(16384, buf)
          update(buf)
        end
      end
      self
    end

    def base64digest str = nil
      ZRuby::OpenSSL.__base64_encode(str ? digest(str) : digest)
    end

    def base64digest!
      ZRuby::OpenSSL.__base64_encode(digest!)
    end
  end

  MD5 = ZRuby::OpenSSL::Digest::MD5
  SHA1 = ZRuby::OpenSSL::Digest::SHA1
  SHA224 = ZRuby::OpenSSL::Digest::SHA224
  SHA256 = ZRuby::OpenSSL::Digest::SHA256
  SHA384 = ZRuby::OpenSSL::Digest::SHA384
  SHA512 = ZRuby::OpenSSL::Digest::SHA512

  class SHA2 < Class
    def initialize bitlen = 256
      @sha2 = case bitlen
      when 256 then SHA256.new
      when 384 then SHA384.new
      when 512 then SHA512.new
      else raise ArgumentError, "unsupported bit length: #{bitlen.inspect}"
      end
      @bitlen = bitlen
    end

    def reset
      @sha2.reset
      self
    end

    def update str
      @sha2.update(str)
      self
    end
    alias << update

    def digest data = nil
      @sha2.digest(data)
    end

    def digest!
      @sha2.digest!
    end

    def hexdigest data = nil
      @sha2.hexdigest(data)
    end
    alias to_s hexdigest

    def hexdigest!
      @sha2.hexdigest!
    end

    def block_length
      @sha2.block_length
    end

    def digest_length
      @sha2.digest_length
    end
    alias size digest_length
    alias length digest_length
  end

  def self.hexencode str
    ZRuby::OpenSSL.__hex_encode(ZRuby::OpenSSL.__coerce_str(str))
  end

  def self.bubblebabble str
    s = ZRuby::OpenSSL.__coerce_str(str).b
    vowels = "aeiouy"
    consonants = "bcdfghklmnprstvzx"
    seed = 1
    out = +"x"
    i = 0
    len = s.bytesize
    loop do
      if i >= len
        out << vowels[seed % 6] << "x" << vowels[seed / 6]
        break
      end
      b1 = s.getbyte(i)
      i += 1
      out << vowels[(((b1 >> 6) & 3) + seed) % 6]
      out << consonants[(b1 >> 2) & 15]
      out << vowels[((b1 & 3) + (seed / 6)) % 6]
      if i >= len
        break
      end
      b2 = s.getbyte(i)
      i += 1
      out << consonants[(b2 >> 4) & 15]
      out << "-"
      out << consonants[b2 & 15]
      seed = (seed * 5 + b1 * 7 + b2) % 36
    end
    out << "x"
  end
end

def Digest name
  Digest.const_get(name)
end
