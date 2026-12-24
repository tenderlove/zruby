# frozen_string_literal: true

class Struct
  include Enumerable
  Primitive.rb_struct_define(self, nil, true)

  class << self
    # @frozen
    #: (*untyped, **untyped) ?{ (Class) -> untyped } -> Class
    def new(...)
      Primitive.send(Struct, :define, self, ...)
    end

    private

    # The nearest class in `klass`'s ancestry that `Struct.new` made, or nil.
    # @frozen
    #: (Class) -> Class?
    def struct_root klass
      until klass.nil?
        return klass unless Primitive.rb_getiv(klass, :__members__).nil?
        klass = klass.superclass
      end
      nil
    end

    # @frozen
    #: (Class, *untyped, **untyped) ?{ (Class) -> untyped } -> Class
    def define parent, *args, **kw, &blk
      name = nil
      name = args.shift if !args.empty? && !args[0].is_a?(Symbol)

      keyword_init = nil
      kw.each do |key, value|
        raise ArgumentError, "unknown keyword: #{key.inspect}" unless key == :keyword_init
        keyword_init = value ? true : value
      end

      members = []
      args.each do |arg|
        mem = if arg.is_a?(Symbol)
          arg
        elsif arg.is_a?(String)
          arg.to_sym
        else
          raise TypeError, "#{arg.inspect} is not a symbol nor a string"
        end
        raise ArgumentError, "invalid struct member: #{mem}" if /\A[A-Za-z_][A-Za-z0-9_]*=\z/.match?(mem.to_s)
        raise ArgumentError, "duplicate member: #{mem}" if members.include?(mem)
        members << mem
      end
      members.freeze

      klass = Primitive.rb_class_new(parent)
      unless name.nil?
        name = Primitive.coerce_to(name, :str)
        raise NameError, "identifier #{name} needs to be constant" unless /\A[A-Z][A-Za-z0-9_]*\z/.match?(name)
        if parent.const_defined?(name, false)
          warn "warning: redefining constant #{parent}::#{name}"
          Primitive.send(parent, :remove_const, name.to_sym)
        end
        parent.const_set(name, klass)
      end
      Primitive.send(parent, :inherited, klass)
      Primitive.rb_setiv(klass, :__members__, members)
      Primitive.rb_setiv(klass, :__keyword_init__, keyword_init)
      Primitive.rb_struct_define(klass, members, true)

      class << klass
        def new(...)
          obj = Primitive.rb_class_alloc(self)
          Primitive.send(obj, :initialize, ...)
          obj
        end
        alias [] new

        def members
          [].concat(Primitive.rb_getiv(Primitive.send(Struct, :struct_root, self), :__members__))
        end

        def keyword_init?
          Primitive.rb_getiv(Primitive.send(Struct, :struct_root, self), :__keyword_init__)
        end

        def inspect
          str = super
          str += "(keyword_init: true)" if keyword_init?
          str
        end
      end

      klass.class_exec(klass, &blk) unless blk.nil?
      klass
    end
  end

  # @frozen
  #: (*untyped, **untyped) -> nil
  def initialize *args, **kw
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    members = struct_members
    len = Primitive.rb_struct_size(self)

    keyword_given = !kw.empty?
    args << kw if keyword_given

    keyword_init = Primitive.rb_getiv(Primitive.send(Struct, :struct_root, self.class), :__keyword_init__)
    by_keyword = if args.empty?
      false
    elsif keyword_init == true
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)" if args.size > 1 || !args[0].is_a?(Hash)
      true
    elsif keyword_init == false
      false
    else
      args.size == 1 && args[0].is_a?(Hash) && keyword_given
    end

    if by_keyword
      i = 0
      until i >= len
        Primitive.rb_struct_aset(self, i, nil)
        i = i.saturating_succ
      end
      unknown = []
      args[0].each do |key, value|
        i = members.index(key.is_a?(String) ? key.to_sym : key)
        if i.nil?
          unknown << key
        else
          Primitive.rb_struct_aset(self, i, value)
        end
      end
      raise ArgumentError, "unknown keywords: #{unknown.join(", ")}" unless unknown.empty?
    else
      raise ArgumentError, "struct size differs" if args.size > len
      i = 0
      until i >= len
        Primitive.rb_struct_aset(self, i, args[i])
        i = i.saturating_succ
      end
    end
    nil
  end

  # @frozen
  #: () -> Array[Symbol]
  def members
    [].concat(struct_members)
  end

  # @frozen
  #: () -> Array
  def to_a
    len = Primitive.rb_struct_size(self)
    out = Primitive.rb_ary_new_capa(len)
    i = 0
    until i >= len
      out << Primitive.rb_struct_aref(self, i)
      i = i.saturating_succ
    end
    out
  end
  alias deconstruct to_a
  alias values to_a

  # @frozen
  #: () -> Integer
  def size
    Primitive.rb_struct_size(self)
  end
  alias length size

  # @frozen
  #: () ?{ (untyped) -> void } -> untyped
  def each
    return to_enum(:each) { size } unless block_given?
    i = 0
    until i >= Primitive.rb_struct_size(self)
      yield Primitive.rb_struct_aref(self, i)
      i = i.saturating_succ
    end
    self
  end

  # @frozen
  #: () ?{ ([Symbol, untyped]) -> void } -> untyped
  def each_pair
    return to_enum(:each_pair) { size } unless block_given?
    members = struct_members
    i = 0
    until i >= Primitive.rb_struct_size(self)
      yield [members[i], Primitive.rb_struct_aref(self, i)]
      i = i.saturating_succ
    end
    self
  end

  #: (untyped) -> untyped
  def [] key
    i = struct_pos(key)
    invalid_struct_pos(key) if i.nil?
    Primitive.rb_struct_aref(self, i)
  end

  #: (untyped, untyped) -> untyped
  def []= key, value
    i = struct_pos(key)
    invalid_struct_pos(key) if i.nil?
    Primitive.rb_struct_aset(self, i, value)
  end

  # @frozen
  #: (*untyped) -> Array
  def values_at *indexes
    len = Primitive.rb_struct_size(self)
    out = []
    indexes.each do |index|
      if index.is_a?(Range)
        first = index.begin.nil? ? 0 : Primitive.coerce_to(index.begin, :long)
        last = index.end.nil? ? len : Primitive.coerce_to(index.end, :long)
        first += len if first < 0
        last += len if last < 0
        last += 1 unless index.end.nil? || index.exclude_end?
        raise RangeError, "#{index} out of range" if first < 0 || first > len
        while first < last
          out << (first < len ? Primitive.rb_struct_aref(self, first) : nil)
          first += 1
        end
      else
        i = Primitive.coerce_to(index, :long)
        invalid_struct_pos(i) if i >= len || i < -len
        i += len if i < 0
        out << Primitive.rb_struct_aref(self, i)
      end
    end
    out
  end

  # @frozen
  #: (untyped, *untyped) -> untyped
  def dig key, *rest
    i = struct_pos(key)
    value = i.nil? ? nil : Primitive.rb_struct_aref(self, i)
    return value if rest.empty? || value.nil?
    raise TypeError, "#{value.class} does not have #dig method" unless Primitive.rb_respond_to(value, :dig)
    value.dig(*rest)
  end

  # @frozen
  #: () ?{ (Symbol, untyped) -> untyped } -> Hash
  def to_h
    members = struct_members
    h = {}
    i = 0
    until i >= Primitive.rb_struct_size(self)
      value = Primitive.rb_struct_aref(self, i)
      if block_given?
        pair = yield members[i], value
        ary = Array.try_convert(pair)
        raise TypeError, "wrong element type #{pair.class} (expected array)" if ary.nil?
        raise ArgumentError, "element has wrong array length (expected 2, was #{ary.length})" unless ary.length.equal?(2)
        h[ary[0]] = ary[1]
      else
        h[members[i]] = value
      end
      i = i.saturating_succ
    end
    h
  end

  # @frozen
  #: (Array[untyped]?) -> Hash
  def deconstruct_keys keys
    return to_h if keys.nil?
    raise TypeError, "wrong argument type #{keys.class} (expected Array or nil)" unless keys.is_a?(Array)
    h = {}
    return h if Primitive.rb_struct_size(self) < keys.size
    keys.each do |key|
      i = struct_pos(key)
      return h if i.nil?
      h[key] = Primitive.rb_struct_aref(self, i)
    end
    h
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal?(other)
    return false unless other.class.equal?(self.class)
    return true unless Primitive.rb_recursion_push(:==, self, other)
    begin
      i = 0
      until i >= Primitive.rb_struct_size(self)
        a = Primitive.rb_struct_aref(self, i)
        b = Primitive.rb_struct_aref(other, i)
        return false unless a.equal?(b) || a == b
        i = i.saturating_succ
      end
      true
    ensure
      Primitive.rb_recursion_pop(:==, self, other)
    end
  end

  # @frozen
  #: (untyped) -> bool
  def eql? other
    return true if equal?(other)
    return false unless other.class.equal?(self.class)
    return true unless Primitive.rb_recursion_push(:eql?, self, other)
    begin
      i = 0
      until i >= Primitive.rb_struct_size(self)
        a = Primitive.rb_struct_aref(self, i)
        b = Primitive.rb_struct_aref(other, i)
        return false unless a.equal?(b) || a.eql?(b)
        i = i.saturating_succ
      end
      true
    ensure
      Primitive.rb_recursion_pop(:eql?, self, other)
    end
  end

  # @frozen
  #: () -> fix
  def hash
    outer = Primitive.rb_recursion_outer(:hash)
    unless Primitive.rb_recursion_push(:hash, self, nil)
      Primitive.rb_throw(:__recursive_hash__, 0) unless outer
      return 0
    end
    Primitive.rb_catch_push(:__recursive_hash__) if outer
    begin
      h = Primitive.rb_hash_start(self.class.hash)
      i = 0
      until i >= Primitive.rb_struct_size(self)
        h = Primitive.rb_hash_uint(h, Primitive.rb_struct_aref(self, i).hash)
        i = i.saturating_succ
      end
      h
    ensure
      Primitive.rb_catch_pop if outer
      Primitive.rb_recursion_pop(:hash, self, nil)
    end
  end

  # @frozen
  #: () -> String
  def inspect
    cname = self.class.to_s
    named = !cname.start_with?("#")
    return "#<struct #{cname}:...>" unless Primitive.rb_recursion_push(:inspect, self, nil)
    begin
      out = named ? "#<struct #{cname}" : "#<struct"
      members = struct_members
      i = 0
      until i >= Primitive.rb_struct_size(self)
        out += i > 0 ? ", " : " "
        name = members[i].to_s
        out += /\A[A-Za-z_][A-Za-z0-9_]*\z/.match?(name) ? name : members[i].inspect
        out += "=" + Primitive.rb_struct_aref(self, i).inspect
        i = i.saturating_succ
      end
      out + ">"
    ensure
      Primitive.rb_recursion_pop(:inspect, self, nil)
    end
  end
  alias to_s inspect

  private

  # @frozen
  #: () -> Array[Symbol]
  def struct_members
    Primitive.rb_getiv(Primitive.send(Struct, :struct_root, self.class), :__members__)
  end

  # @frozen
  #: (Struct) -> void
  def initialize_copy orig
    i = 0
    until i >= Primitive.rb_struct_size(self)
      Primitive.rb_struct_aset(self, i, Primitive.rb_struct_aref(orig, i))
      i = i.saturating_succ
    end
  end

  # `key`'s index into the values, or nil when it names no member.
  # @frozen
  #: (untyped) -> Integer?
  def struct_pos key
    if key.is_a?(Symbol) || key.is_a?(String)
      return struct_members.index(key.to_sym)
    end
    len = Primitive.rb_struct_size(self)
    i = Primitive.coerce_to(key, :long)
    i += len if i < 0
    i < 0 || i >= len ? nil : i
  end

  # @frozen
  #: (untyped) -> bot
  def invalid_struct_pos key
    unless key.is_a?(Integer)
      raise NameError, "no member '#{key}' in struct" if key.is_a?(Symbol) || key.is_a?(String)
      key = Primitive.coerce_to(key, :long)
    end
    len = Primitive.rb_struct_size(self)
    raise IndexError, "offset #{key} too small for struct(size:#{len})" if key < 0
    raise IndexError, "offset #{key} too large for struct(size:#{len})"
  end
end

# Here and not in process.rb, which loads before `Struct`.
Process::Tms = Struct.new(:utime, :stime, :cutime, :cstime)

class Process::Tms
  # @rbs!
  #   def self.new: (*untyped, **untyped) -> instance
  #   def self.[]: (*untyped, **untyped) -> instance
  #   def self.members: () -> Array
  #   def self.keyword_init?: () -> bool?
  #   def self.inspect: () -> String
  #   def utime: () -> untyped
  #   def utime=: (untyped) -> untyped
  #   def stime: () -> untyped
  #   def stime=: (untyped) -> untyped
  #   def cutime: () -> untyped
  #   def cutime=: (untyped) -> untyped
  #   def cstime: () -> untyped
  #   def cstime=: (untyped) -> untyped
end
