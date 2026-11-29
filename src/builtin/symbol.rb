# encoding: us-ascii
class Symbol
  # @frozen
  #: () -> String
  def to_s
    Primitive.rb_builtin_sym_to_s(self)
  end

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

  # @frozen
  #: () -> Integer
  def length
    to_s.length
  end

  # @frozen
  #: () -> Integer
  def size
    to_s.length
  end

  # @frozen
  #: (untyped) -> Integer?
  def <=> other
    return nil unless other.is_a? Symbol
    to_s <=> other.to_s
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
    ":" + to_s
  end

  # @frozen
  #: (Regexp | String) -> Integer?
  def =~ pattern
    to_s =~ pattern
  end

  # @frozen
  #: (Regexp | String) ?{ (MatchData) -> untyped } -> MatchData?
  def match pattern, &blk
    to_s.match(pattern, &blk)
  end

  # @frozen
  #: (Regexp | String) -> bool
  def match? pattern
    to_s.match?(pattern)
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
