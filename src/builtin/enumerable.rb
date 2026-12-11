# frozen_string_literal: true

module Enumerable
  # @frozen
  #: () -> Array
  def to_a
    out = []
    each { |item, argc| Primitive.pack_args; out << item }
    out
  end

  # @frozen
  #: () -> Hash[untyped, untyped]
  #: () { (untyped) -> [untyped, untyped] } -> Hash[untyped, untyped]
  def to_h
    h = {}
    has_block = block_given?
    each do |item, argc|
      Primitive.pack_args
      item = yield item if has_block
      pair = Array.try_convert(item)
      raise TypeError, "wrong element type #{item.class} (expected array)" unless pair
      raise ArgumentError, "element has wrong array length (expected 2, was #{pair.length})" unless pair.length.equal?(2)
      h[pair[0]] = pair[1]
    end
    h
  end

  # @frozen
  #: () ?{ (untyped) -> void } -> (self | Enumerator)
  def reverse_each
    return to_enum(:reverse_each) { enum_size } unless block_given?
    to_a.reverse_each { |item| yield item }
    self
  end

  # @frozen
  #: () ?{ (untyped, Integer) -> void } -> untyped
  def each_with_index
    return to_enum(:each_with_index) { enum_size } unless block_given?
    i = 0
    each do |item, argc|
      Primitive.pack_args
      yield item, i
      i = i.saturating_succ
    end
    self
  end

  # @frozen
  #: (untyped) ?{ (untyped, untyped) -> void } -> untyped
  def each_with_object memo
    return to_enum(:each_with_object, memo) { enum_size } unless block_given?
    each { |item, argc| Primitive.pack_args; yield item, memo }
    memo
  end

  # @frozen
  #: (untyped) ?{ (untyped) -> untyped } -> Array
  def grep pattern
    out = []
    each do |item, argc|
      Primitive.pack_args
      out << (block_given? ? yield(item) : item) if pattern === item
    end
    out
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> boolish } -> fix
  def count *args
    n = 0
    if args.length > 0
      warn "warning: given block not used" if block_given?
      each { |item, argc| Primitive.pack_args; n = n.saturating_succ if item == args[0] }
    elsif block_given?
      each { |item, argc| Primitive.pack_args; n = n.saturating_succ if (argc.equal?(1) ? yield(item) : yield(*item)) }
    else
      each { |_, argc| Primitive.pack_args; n = n.saturating_succ }
    end
    n
  end

  # @frozen
  #: (untyped) -> bool
  def include? item
    each { |elem, argc| Primitive.pack_args; return true if elem == item }
    false
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> untyped
  def find
    return to_enum(:find) unless block_given?
    each { |item, argc| Primitive.pack_args; return item if yield item }
    nil
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> boolish } -> untyped
  def find_index *args
    i = 0
    if args.length > 0
      each do |item, argc|
        Primitive.pack_args
        return i if item == args[0]
        i = i.saturating_succ
      end
    else
      each do |item, argc|
        Primitive.pack_args
        return i if (argc.equal?(1) ? yield(item) : yield(*item))
        i = i.saturating_succ
      end
    end
    nil
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def map
    return to_enum(:map) { enum_size } unless block_given?
    out = []
    each { |item, argc| Primitive.pack_args; out << (argc.equal?(1) ? yield(item) : yield(*item)) }
    out
  end

  # One level of flattening, as in CRuby: an Array the block answers spreads,
  # anything else is pushed whole.
  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def flat_map
    return to_enum(:flat_map) { enum_size } unless block_given?
    out = []
    each do |item, argc|
      Primitive.pack_args
      result = (argc.equal?(1) ? yield(item) : yield(*item))
      if result.is_a? Array
        result.each { |elem| out << elem }
      else
        out << result
      end
    end
    out
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def select
    return to_enum(:select) { enum_size } unless block_given?
    out = []
    each { |item, argc| Primitive.pack_args; out << item if yield item }
    out
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def reject
    return to_enum(:reject) { enum_size } unless block_given?
    out = []
    each { |item, argc| Primitive.pack_args; out << item unless yield item }
    out
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def filter_map
    return to_enum(:filter_map) { enum_size } unless block_given?
    out = []
    each do |item, argc|
      Primitive.pack_args
      result = (argc.equal?(1) ? yield(item) : yield(*item))
      out << result if result
    end
    out
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def any? pattern = no_pat = true
    if !no_pat
      warn "given block not used" if block_given?
      each { |item, argc| Primitive.pack_args; return true if pattern === item }
    elsif block_given?
      each { |item, argc| Primitive.pack_args; return true if (argc.equal?(1) ? yield(item) : yield(*item)) }
    else
      # Without a block an element stands for itself, so the test is truthiness.
      each { |item, argc| Primitive.pack_args; return true if item }
    end
    false
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def all? pattern = no_pat = true
    if !no_pat
      warn "given block not used" if block_given?
      each { |item, argc| Primitive.pack_args; return false unless pattern === item }
    elsif block_given?
      each { |item, argc| Primitive.pack_args; return false unless (argc.equal?(1) ? yield(item) : yield(*item)) }
    else
      each { |item, argc| Primitive.pack_args; return false unless item }
    end
    true
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def none? pattern = no_pat = true
    if !no_pat
      warn "given block not used" if block_given?
      each { |item, argc| Primitive.pack_args; return false if pattern === item }
    elsif block_given?
      each { |item, argc| Primitive.pack_args; return false if (argc.equal?(1) ? yield(item) : yield(*item)) }
    else
      each { |item, argc| Primitive.pack_args; return false if item }
    end
    true
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def one? pattern = no_pat = true
    n = 0
    if !no_pat
      warn "given block not used" if block_given?
      each do |item, argc|
        Primitive.pack_args
        next unless pattern === item
        n = n.saturating_succ
        return false if n > 1
      end
    elsif block_given?
      each do |item, argc|
        Primitive.pack_args
        next unless (argc.equal?(1) ? yield(item) : yield(*item))
        n = n.saturating_succ
        return false if n > 1
      end
    else
      each do |item, argc|
        Primitive.pack_args
        next unless item
        n = n.saturating_succ
        return false if n > 1
      end
    end
    n.equal? 1
  end

  # `inject`, `inject(init)`, `inject(sym)` and `inject(init, sym)`. A lone
  # argument is the initial value when there is a block and the operator symbol
  # when there is not, which is how CRuby's `enum_inject` reads its arguments.
  # @frozen
  #: (*untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def inject *args
    if args.length > 1
      memo = args[0]
      sym = args[1]
    elsif args.length.equal? 1
      if block_given?
        memo = args[0]
        sym = nil
      else
        memo = nil
        sym = args[0]
      end
    else
      memo = nil
      sym = nil
    end

    # No initial value means the first element becomes one rather than being
    # folded in, so the fold has to know whether it has seen anything yet.
    started = args.length > 1 || (args.length.equal?(1) && block_given?)
    each do |item, argc|
      Primitive.pack_args
      if started
        memo = sym.nil? ? yield(memo, item) : memo.send(sym, item)
      else
        memo = item
        started = true
      end
    end
    memo
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> untyped } -> untyped
  def sum init = 0
    # CRuby's enum_sum, the same as Array#sum: exact for Integers and
    # Rationals, Kahan-Babuska compensated from the first Float on.
    v = init
    float = v.is_a?(Float)
    f = float ? v : 0.0
    c = 0.0
    has_block = block_given?
    each do |item, argc|
      Primitive.pack_args
      e = has_block ? yield(item) : item
      if !float && e.is_a?(Float) && (v.is_a?(Integer) || v.is_a?(Rational))
        float = true
        f = v.to_f
      end
      if !float
        v = v + e
      elsif e.is_a?(Float) || e.is_a?(Integer) || e.is_a?(Rational)
        x = e.to_f
        if f.nan?
        elsif x.nan?
          f = x
        elsif x.infinite?
          f = f.infinite? && (x > 0) != (f > 0) ? Float::NAN : x
        elsif !f.infinite?
          t = f + x
          c += f.abs >= x.abs ? (f - t) + x : (x - t) + f
          f = t
        end
      else
        float = false
        v = f + e
      end
    end
    float ? f + c : v
  end

  # @frozen
  #: (?untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def max n = nil
    raise NotImplementedError, "Enumerable#max(n)" unless n.nil?
    best = nil
    seen = false
    if block_given?
      each do |item, argc|
        Primitive.pack_args
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(yield(item, best), item, best), item, best)
          best = item if c > 0
        else
          best = item
          seen = true
        end
      end
    else
      each do |item, argc|
        Primitive.pack_args
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(item <=> best, item, best), item, best)
          best = item if c > 0
        else
          best = item
          seen = true
        end
      end
    end
    best
  end

  # @frozen
  #: (?untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def min n = nil
    raise NotImplementedError, "Enumerable#min(n)" unless n.nil?
    best = nil
    seen = false
    if block_given?
      each do |item, argc|
        Primitive.pack_args
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(yield(item, best), item, best), item, best)
          best = item if c < 0
        else
          best = item
          seen = true
        end
      end
    else
      each do |item, argc|
        Primitive.pack_args
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(item <=> best, item, best), item, best)
          best = item if c < 0
        else
          best = item
          seen = true
        end
      end
    end
    best
  end

  # @frozen
  #: (?Integer?) ?{ (untyped) -> untyped } -> (untyped | Enumerator)
  def min_by n = nil
    return to_enum(:min_by, n) { enum_size } unless block_given?
    return sort_by { |x| yield x }.first(n) unless n.nil?
    best = nil
    best_key = nil
    seen = false
    each do |item, argc|
      Primitive.pack_args
      key = yield(item)
      if !seen || Primitive.rb_cmpint(Primitive.rb_ensure_cmp(key <=> best_key, key, best_key), key, best_key) < 0
        best = item
        best_key = key
        seen = true
      end
    end
    best
  end

  # @frozen
  #: (?Integer?) ?{ (untyped) -> untyped } -> (untyped | Enumerator)
  def max_by n = nil
    return to_enum(:max_by, n) { enum_size } unless block_given?
    return sort_by { |x| yield x }.reverse.first(n) unless n.nil?
    best = nil
    best_key = nil
    seen = false
    each do |item, argc|
      Primitive.pack_args
      key = yield(item)
      if !seen || Primitive.rb_cmpint(Primitive.rb_ensure_cmp(key <=> best_key, key, best_key), key, best_key) > 0
        best = item
        best_key = key
        seen = true
      end
    end
    best
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def sort_by
    return to_enum(:sort_by) { enum_size } unless block_given?
    keys = []
    vals = []
    each do |item, argc|
      Primitive.pack_args
      keys << yield(item)
      vals << item
    end
    order = sorted_order(keys.length) do |i, j|
      x = keys[i]
      y = keys[j]
      Primitive.rb_cmpint(Primitive.rb_ensure_cmp(x <=> y, x, y), x, y)
    end
    order.map { |i| vals[i] }
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> Integer } -> Array
  def sort &block
    vals = []
    each do |item, argc|
      Primitive.pack_args
      vals << item
    end
    order = if block
      sorted_order(vals.length) do |i, j|
        x = vals[i]
        y = vals[j]
        Primitive.rb_cmpint(block.call(x, y), x, y)
      end
    else
      sorted_order(vals.length) do |i, j|
        x = vals[i]
        y = vals[j]
        Primitive.rb_cmpint(Primitive.rb_ensure_cmp(x <=> y, x, y), x, y)
      end
    end
    order.map { |i| vals[i] }
  end

  # @frozen
  #: (*untyped) -> untyped
  def first *args
    if args.length.equal? 0
      each { |item, argc| Primitive.pack_args; return item }
      return nil
    end

    n = args[0]
    out = []
    return out if n <= 0
    each do |item, argc|
      Primitive.pack_args
      out << item
      return out if out.length >= n
    end
    out
  end

  # @frozen
  #: (Integer) -> Array
  def take n
    n = Primitive.coerce_to(n, :int)
    ::Kernel.raise ArgumentError, "attempt to take negative size" if n < 0
    first(n)
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def partition
    return to_enum(:partition) { enum_size } unless block_given?
    yes = []
    no = []
    each do |item, argc|
      Primitive.pack_args
      if yield item
        yes << item
      else
        no << item
      end
    end
    [yes, no]
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Hash | Enumerator)
  def group_by
    return to_enum(:group_by) { enum_size } unless block_given?
    out = {}
    each do |item, argc|
      Primitive.pack_args
      key = yield item
      out[key] ||= []
      out[key] << item
    end
    out
  end

  # @frozen
  #: () -> Hash
  def tally
    out = {}
    each do |item, argc|
      Primitive.pack_args
      out[item] ||= 0
      out[item] = out[item].succ
    end
    out
  end

  # @frozen
  #: (Integer) ?{ (Array) -> void } -> untyped
  def each_slice n
    raise ArgumentError, "invalid slice size" if n <= 0
    return to_enum(:each_slice, n) { (s = enum_size) && (s + n - 1) / n } unless block_given?
    group = []
    each do |item, argc|
      Primitive.pack_args
      group << item
      if group.length >= n
        yield group
        group = []
      end
    end
    yield group if group.length > 0
    self
  end

  # @frozen
  #: (Integer) ?{ (Array) -> void } -> untyped
  def each_cons n
    raise ArgumentError, "invalid size" if n <= 0
    return to_enum(:each_cons, n) { (s = enum_size) && [s - n + 1, 0].max } unless block_given?
    window = []
    each do |item, argc|
      Primitive.pack_args
      window << item
      window.shift if window.length > n
      yield window.dup if window.length.equal? n
    end
    self
  end

  alias collect map
  alias collect_concat flat_map
  alias detect find
  alias entries to_a
  alias filter select
  alias find_all select
  alias member? include?
  alias reduce inject
  private

  # What a blockless call's Enumerator reports as its size.
  # @frozen
  #: () -> Integer?
  def enum_size
    respond_to?(:size) ? size : nil
  end

  # The indices 0...n in sorted order: a stable bottom-up merge sort, with the block
  # comparing two indices.
  # @frozen
  #: (Integer) { (Integer, Integer) -> Integer } -> Array[Integer]
  def sorted_order n
    src = []
    i = 0
    while i < n
      src << i
      i = i.saturating_succ
    end
    dst = src.dup

    width = 1
    while width < n
      lo = 0
      while lo < n
        mid = lo + width
        mid = n if mid > n
        hi = mid + width
        hi = n if hi > n
        a = lo
        b = mid
        k = lo
        while k < hi
          if a < mid && b < hi
            if yield(src[a], src[b]) <= 0
              dst[k] = src[a]
              a = a.saturating_succ
            else
              dst[k] = src[b]
              b = b.saturating_succ
            end
          elsif a < mid
            dst[k] = src[a]
            a = a.saturating_succ
          else
            dst[k] = src[b]
            b = b.saturating_succ
          end
          k = k.saturating_succ
        end
        lo = hi
      end
      src, dst = dst, src
      width = width + width
    end
    src
  end
end

# `each` plus this module is the whole contract, and all of these have `each`.
# Hash's pairs ride on `Hash#each` packing them for a one-parameter block.
class Array
  include Enumerable
end

class Set
  include Enumerable
end

module Enumerable
  # @frozen
  #: (?Class, *untyped) ?{ (untyped) -> untyped } -> Set
  def to_set klass = Set, *args, &block
    klass.new(self, *args, &block)
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> Enumerator
  def chunk &block
    return to_enum(:chunk) { enum_size } if block.nil?
    enumerable = self
    Enumerator.new do |yielder|
      prev_value = nil
      prev_elts = nil
      enumerable.each do |item, argc|
        Primitive.pack_args
        v = block.call(item)
        if v.equal?(:_alone)
          unless prev_elts.nil?
            yielder << [prev_value, prev_elts]
            prev_value = nil
            prev_elts = nil
          end
          yielder << [v, [item]]
        elsif v.nil? || v.equal?(:_separator)
          unless prev_elts.nil?
            yielder << [prev_value, prev_elts]
            prev_value = nil
            prev_elts = nil
          end
        elsif v.is_a?(Symbol) && v.name.getbyte(0) == 95
          raise RuntimeError, "symbols beginning with an underscore are reserved"
        elsif prev_elts.nil?
          prev_value = v
          prev_elts = [item]
        elsif prev_value == v
          prev_elts << item
        else
          yielder << [prev_value, prev_elts]
          prev_value = v
          prev_elts = [item]
        end
      end
      yielder << [prev_value, prev_elts] unless prev_elts.nil?
    end
  end
end

class Range
  include Enumerable
end

class Hash
  include Enumerable
end
