# encoding: us-ascii
class Symbol
  class << self
    undef_method :new if method_defined?(:new)

    # @frozen
    #: () -> Array[Symbol]
    def all_symbols
      Primitive.rb_sym_all_symbols
    end
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    equal?(other)
  end
  alias === ==

  # @frozen
  #: () -> String
  def to_s
    Primitive.rb_builtin_sym_to_s(self)
  end
  alias id2name to_s

  # @frozen
  #: () -> String
  def name
    Primitive.rb_builtin_sym_to_s(self)
  end

  # @frozen
  #: () -> Encoding
  def encoding
    to_s.encoding
  end

  # @frozen
  #: () -> Symbol
  def to_sym
    self
  end
  alias intern to_sym

  # @frozen
  #: () -> Integer
  def length
    to_s.length
  end
  alias size length

  # @frozen
  #: () -> bool
  def empty?
    to_s.empty?
  end

  # @frozen
  #: (untyped) -> Integer?
  def <=> other
    return nil unless other.is_a? Symbol
    to_s <=> other.to_s
  end

  # @frozen
  #: (untyped) -> Integer?
  def casecmp other
    return nil unless other.is_a? Symbol
    to_s.casecmp(other.to_s)
  end

  # @frozen
  #: (untyped) -> bool?
  def casecmp? other
    return nil unless other.is_a? Symbol
    to_s.casecmp?(other.to_s)
  end

  # @frozen
  #: () -> Symbol
  def succ
    to_s.succ.to_sym
  end
  alias next succ

  # @frozen
  #: () -> Symbol
  def upcase
    to_s.upcase.to_sym
  end

  # @frozen
  #: () -> Symbol
  def downcase
    to_s.downcase.to_sym
  end

  # @frozen
  #: () -> Symbol
  def capitalize
    to_s.capitalize.to_sym
  end

  # @frozen
  #: () -> Symbol
  def swapcase
    to_s.swapcase.to_sym
  end

  # @frozen
  #: () -> String
  def inspect
    Primitive.rb_sym_inspect(self)
  end

  # @frozen
  #: (*untyped) -> String?
  def [] *args
    to_s[*args]
  end
  alias slice []

  # @frozen
  #: (*untyped) -> bool
  def start_with? *prefixes
    to_s.start_with?(*prefixes)
  end

  # @frozen
  #: (*untyped) -> bool
  def end_with? *suffixes
    to_s.end_with?(*suffixes)
  end

  # @frozen
  #: (untyped) -> Integer?
  def =~ pattern
    to_s =~ pattern
  end

  # @frozen
  #: (Regexp | String, ?Integer) ?{ (MatchData) -> untyped } -> untyped
  def match pattern, pos = 0, &blk
    to_s.match(pattern, pos, &blk)
  end

  # @frozen
  #: (Regexp | String, ?Integer) -> bool
  def match? pattern, pos = 0
    to_s.match?(pattern, pos)
  end

  # @frozen
  #: () -> Proc
  def to_proc
    # Assigned once, so `Ractor.make_shareable` can take the proc along.
    sym = self
    cref = Primitive.rb_caller_cref
    if Primitive.rb_cref_has_refinements(cref)
      pr = ->(recv, *args, &blk) { recv.public_send(sym, *args, &blk) }
      Primitive.rb_setiv(pr, :__symbol__, true)
      return Primitive.rb_block_inherit_refinements(pr, cref)
    end
    cached = Primitive.rb_sym_proc_lookup(self)
    return cached unless cached.nil?
    pr = ->(recv, *args, &blk) { recv.public_send(sym, *args, &blk) }
    Primitive.rb_setiv(pr, :__symbol__, true)
    Primitive.rb_sym_proc_store(self, pr)
  end
end
