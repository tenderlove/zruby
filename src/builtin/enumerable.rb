# frozen_string_literal: true

module Enumerable
  #: () -> Array
  def to_a
    out = []
    each { |item| out << item }
    out
  end

  #: () ?{ (untyped, Integer) -> void } -> untyped
  def each_with_index
    raise NotImplementedError, "Enumerable#each_with_index without a block needs Enumerator" unless block_given?
    i = 0
    each do |item|
      yield item, i
      i = i.saturating_succ
    end
    self
  end

  #: (untyped) ?{ (untyped, untyped) -> void } -> untyped
  def each_with_object memo
    raise NotImplementedError, "Enumerable#each_with_object without a block needs Enumerator" unless block_given?
    each { |item| yield item, memo }
    memo
  end

  #: (*untyped) ?{ (untyped) -> boolish } -> fix
  def count *args
    n = 0
    if args.length > 0
      each { |item| n = n.saturating_succ if item == args[0] }
    elsif block_given?
      each { |item| n = n.saturating_succ if yield item }
    else
      each { |_| n = n.saturating_succ }
    end
    n
  end

  #: (untyped) -> bool
  def include? item
    each { |elem| return true if elem == item }
    false
  end

  #: () ?{ (untyped) -> boolish } -> untyped
  def find
    raise NotImplementedError, "Enumerable#find without a block needs Enumerator" unless block_given?
    each { |item| return item if yield item }
    nil
  end

  #: (*untyped) ?{ (untyped) -> boolish } -> untyped
  def find_index *args
    i = 0
    if args.length > 0
      each do |item|
        return i if item == args[0]
        i = i.saturating_succ
      end
    else
      each do |item|
        return i if yield item
        i = i.saturating_succ
      end
    end
    nil
  end

  #: () ?{ (untyped) -> untyped } -> Array
  def map
    raise NotImplementedError, "Enumerable#map without a block needs Enumerator" unless block_given?
    out = []
    each { |item| out << yield(item) }
    out
  end

  # One level of flattening, as in CRuby: an Array the block answers spreads,
  # anything else is pushed whole.
  #: () ?{ (untyped) -> untyped } -> Array
  def flat_map
    raise NotImplementedError, "Enumerable#flat_map without a block needs Enumerator" unless block_given?
    out = []
    each do |item|
      result = yield item
      if result.is_a? Array
        result.each { |elem| out << elem }
      else
        out << result
      end
    end
    out
  end

  #: () ?{ (untyped) -> boolish } -> Array
  def select
    raise NotImplementedError, "Enumerable#select without a block needs Enumerator" unless block_given?
    out = []
    each { |item| out << item if yield item }
    out
  end

  #: () ?{ (untyped) -> boolish } -> Array
  def reject
    raise NotImplementedError, "Enumerable#reject without a block needs Enumerator" unless block_given?
    out = []
    each { |item| out << item unless yield item }
    out
  end

  #: () ?{ (untyped) -> untyped } -> Array
  def filter_map
    raise NotImplementedError, "Enumerable#filter_map without a block needs Enumerator" unless block_given?
    out = []
    each do |item|
      result = yield item
      out << result if result
    end
    out
  end

  #: () ?{ (untyped) -> boolish } -> bool
  def any?
    if block_given?
      each { |item| return true if yield item }
    else
      # Without a block an element stands for itself, so the test is truthiness.
      each { |item| return true if item }
    end
    false
  end

  #: () ?{ (untyped) -> boolish } -> bool
  def all?
    if block_given?
      each { |item| return false unless yield item }
    else
      each { |item| return false unless item }
    end
    true
  end

  #: () ?{ (untyped) -> boolish } -> bool
  def none?
    if block_given?
      each { |item| return false if yield item }
    else
      each { |item| return false if item }
    end
    true
  end

  #: () ?{ (untyped) -> boolish } -> bool
  def one?
    n = 0
    if block_given?
      each do |item|
        next unless yield item
        n = n.saturating_succ
        return false if n > 1
      end
    else
      each do |item|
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
    each do |item|
      if started
        memo = sym.nil? ? yield(memo, item) : memo.send(sym, item)
      else
        memo = item
        started = true
      end
    end
    memo
  end

  #: (?untyped) ?{ (untyped) -> untyped } -> untyped
  def sum init = 0
    memo = init
    if block_given?
      each { |item| memo = memo + yield(item) }
    else
      each { |item| memo = memo + item }
    end
    memo
  end

  #: (?untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def max n = nil
    raise NotImplementedError, "Enumerable#max(n)" unless n.nil?
    best = nil
    seen = false
    if block_given?
      each do |item|
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(yield(item, best), item, best), item, best)
          best = item if c > 0
        else
          best = item
          seen = true
        end
      end
    else
      each do |item|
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

  #: (?untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def min n = nil
    raise NotImplementedError, "Enumerable#min(n)" unless n.nil?
    best = nil
    seen = false
    if block_given?
      each do |item|
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(yield(item, best), item, best), item, best)
          best = item if c < 0
        else
          best = item
          seen = true
        end
      end
    else
      each do |item|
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

  # A bottom-up merge sort over the keys, carrying each element along by index.
  #: () ?{ (untyped) -> untyped } -> Array
  def sort_by
    raise NotImplementedError, "Enumerable#sort_by without a block needs Enumerator" unless block_given?
    keys = []
    vals = []
    each do |item|
      keys << yield(item)
      vals << item
    end

    n = keys.length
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
            x = keys[src[a]]
            y = keys[src[b]]
            c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(x <=> y, x, y), x, y)
            if c <= 0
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

    out = []
    i = 0
    while i < n
      out << vals[src[i]]
      i = i.saturating_succ
    end
    out
  end

  #: (*untyped) -> untyped
  def first *args
    if args.length.equal? 0
      each { |item| return item }
      return nil
    end

    n = args[0]
    out = []
    return out if n <= 0
    each do |item|
      out << item
      return out if out.length >= n
    end
    out
  end

  #: () ?{ (untyped) -> boolish } -> Array
  def partition
    raise NotImplementedError, "Enumerable#partition without a block needs Enumerator" unless block_given?
    yes = []
    no = []
    each do |item|
      if yield item
        yes << item
      else
        no << item
      end
    end
    [yes, no]
  end

  #: () ?{ (untyped) -> untyped } -> Hash
  def group_by
    raise NotImplementedError, "Enumerable#group_by without a block needs Enumerator" unless block_given?
    out = {}
    each do |item|
      key = yield item
      out[key] ||= []
      out[key] << item
    end
    out
  end

  #: () -> Hash
  def tally
    out = {}
    each do |item|
      out[item] ||= 0
      out[item] = out[item].succ
    end
    out
  end

  #: (Integer) ?{ (Array) -> void } -> untyped
  def each_slice n
    raise ArgumentError, "invalid slice size" if n <= 0
    raise NotImplementedError, "Enumerable#each_slice without a block needs Enumerator" unless block_given?
    group = []
    each do |item|
      group << item
      if group.length >= n
        yield group
        group = []
      end
    end
    yield group if group.length > 0
    self
  end

  #: (Integer) ?{ (Array) -> void } -> untyped
  def each_cons n
    raise ArgumentError, "invalid size" if n <= 0
    raise NotImplementedError, "Enumerable#each_cons without a block needs Enumerator" unless block_given?
    window = []
    each do |item|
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
  alias member? include?
  alias reduce inject
end

# `each` plus this module is the whole contract, and all of these have `each`.
# Hash's pairs ride on `Hash#each` packing them for a one-parameter block.
class Array
  include Enumerable
end

class Set
  include Enumerable
end

class Range
  include Enumerable
end

class Hash
  include Enumerable
end
