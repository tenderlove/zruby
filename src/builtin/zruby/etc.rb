# frozen_string_literal: true

module ZRuby
  module Etc
    #: () -> Array[Integer]
    def self.sysconf_constants
      Primitive.rb_etc_constants
    end

    # Converts a uid or gid argument the way a C `unsigned int` parameter would.
    #: (untyped) -> Integer
    def self.to_id id
      Integer === id ? id : Primitive.coerce_to(id, :long)
    end

    #: (Integer, ?(Integer | String)?) -> Array[untyped]?
    def self.passwd op, key = nil
      Primitive.rb_etc_passwd(op, key)
    end

    #: (Integer, ?(Integer | String)?) -> Array[untyped]?
    def self.group op, key = nil
      Primitive.rb_etc_group(op, key)
    end

    #: (Integer) -> Integer?
    def self.sysconf name
      Primitive.rb_etc_sysconf(name)
    end

    #: (Integer) -> String?
    def self.confstr name
      Primitive.rb_etc_confstr(name)
    end

    #: () -> Array[String]
    def self.uname
      Primitive.rb_etc_uname
    end

    #: () -> String?
    def self.getlogin
      Primitive.rb_etc_getlogin
    end

    #: () -> Integer
    def self.nprocessors
      Primitive.rb_etc_nprocessors
    end
  end
end
