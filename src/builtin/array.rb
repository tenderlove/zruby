# frozen_string_literal: true

#: [Elem]
class Array
  # The natives in `src/array.zig`, plus the `to_s` alias below. `[]`, `pop`,
  # `shift` and `delete` answer with an element, so they are `untyped` and
  # contribute no row.
  #
  # @rbs!
  #   def length: () -> fix
  #   def <<: (untyped) -> Array
  #   def dup: () -> Array
  #   def include?: (untyped) -> bool
  #   def unshift: (*untyped) -> Array
  #   def to_s: () -> String

  # @frozen
  #: (*untyped) -> Array
  def self.[] *ary
    return ary if equal?(Array)
    allocate.replace(ary)
  end

  # @frozen
  #: (untyped) -> Array?
  def self.try_convert obj
    return obj if Primitive.rb_builtin_is_array(obj)
    return nil unless Primitive.rb_respond_to(obj, :to_ary)
    res = obj.to_ary
    return res if res.nil? || Primitive.rb_builtin_is_array(res)
    raise TypeError, "can't convert #{obj.class} into Array (#{obj.class}#to_ary gives #{res.class})"
  end

  # `Array.new(3)` -> `[nil, nil, nil]`, `Array.new(3, :x)` -> three `:x`, and
  # `Array.new(3) { |i| ... }` -> the block's answer per index. `Class#new`
  # allocates an empty Array and hands the arguments — and the block — here.
  #
  # @frozen
  # @rbs self: Array
  #: (*untyped) ?{ (Integer) -> untyped } -> Array
  def initialize *args
    if args.empty?
      if block_given? && $VERBOSE
        loc = caller_locations(1, 1)&.first
        prefix = loc ? "#{loc.path}:#{loc.lineno}: " : ""
        warn "#{prefix}warning: given block not used"
      end
      clear
      return self
    end
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..2)" if args.size > 2

    if args.size == 1
      arg = args[0]
      return replace(arg) if Primitive.rb_builtin_is_array(arg)
      if arg.respond_to?(:to_ary, true)
        converted = arg.__send__(:to_ary)
        unless nil.equal?(converted)
          unless Primitive.rb_builtin_is_array(converted)
            raise TypeError, "can't convert #{arg.class} to Array (#{arg.class}#to_ary gives #{converted.class})"
          end
          return replace(converted)
        end
      end
    end

    n = begin
      Primitive.coerce_to(args[0], :long)
    rescue RangeError
      if args[0].is_a?(Integer) && args[0] >= -(1 << 63) && args[0] < (1 << 63)
        raise ArgumentError, "array size too big"
      end
      raise
    end
    raise ArgumentError, "negative array size" if n < 0
    raise ArgumentError, "array size too big" if n > (1 << 30)

    warn "warning: block supersedes default value argument" if args.size == 2 && block_given?
    default = args.size == 2 ? args[1] : nil
    clear
    i = 0
    if block_given?
      while i < n
        self << yield(i)
        i = i.saturating_succ
      end
    else
      while i < n
        self << default
        i = i.saturating_succ
      end
    end
    self
  end

  # @frozen
  # @rbs self: Array
  #: () ?{ (untyped) -> void } -> (Array | Enumerator)
  def each
    return to_enum(:each) { size } unless block_given?
    i = 0
    until i >= length
      yield self[i]
      i = i.saturating_succ
    end
    self
  end

  # @frozen
  #: (?Integer) -> untyped
  def first n = unspecified = true
    return self[0] if unspecified

    n = Primitive.coerce_to(n, :long)
    raise ArgumentError, "negative array size" if n < 0
    limit = n < length ? n : length
    out = []
    i = 0
    until i >= limit
      out << self[i]
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (?Integer) -> untyped
  def last n = unspecified = true
    return self[-1] if unspecified

    n = Primitive.coerce_to(n, :long)
    raise ArgumentError, "negative array size" if n < 0
    i = n < length ? length - n : 0
    out = []
    until i >= length
      out << self[i]
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: () -> Array
  def reverse
    out = []
    i = length
    until i == 0
      i -= 1
      out << self[i]
    end
    out
  end

  # @frozen
  #: () -> self
  def reverse!
    replace reverse
  end

  # @frozen
  #: () ?{ (untyped) -> void } -> (self | Enumerator)
  def reverse_each
    return to_enum(:reverse_each) { size } unless block_given?
    i = length
    until i == 0
      i -= 1
      yield self[i]
    end
    self
  end

  # @frozen
  #: (untyped, *untyped) ?{ (untyped) -> untyped } -> untyped
  def fetch index, *default
    if default.length > 1
      raise ArgumentError, "wrong number of arguments (given #{default.length + 1}, expected 1..2)"
    end
    warn "warning: block supersedes default value argument" if block_given? && default.length > 0
    idx = Primitive.coerce_to(index, :long)
    len = length
    orig_idx = idx
    idx += len if idx < 0
    if idx < 0 || idx >= len
      return yield(index) if block_given?
      return default[0] if default.length > 0
      bounds = len == 0 ? "0...0" : "-#{len}...#{len}"
      raise IndexError, "index #{orig_idx} outside of array bounds: #{bounds}"
    end
    self[idx]
  end

  # @frozen
  #: (?Integer?) -> Array
  def flatten depth = -1
    out = []
    flatten_into out, self, (depth.nil? ? -1 : Primitive.coerce_to(depth, :long))
    out
  end

  # @frozen
  #: (?Integer?) -> Array?
  def flatten! depth = -1
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    d = depth.nil? ? -1 : Primitive.coerce_to(depth, :long)
    return nil if d == 0
    out = []
    return nil unless flatten_into(out, self, d)
    replace out
  end

  # @frozen
  #: (String, ?buffer: String?) -> String
  def pack fmt, buffer: nil
    Primitive.rb_ary_pack(self, Primitive.coerce_to(fmt, :str), buffer)
  end

  # @frozen
  #: () -> Array
  def to_a
    # CRuby's `rb_ary_to_a` answers self for a plain Array; a subclass gets a new
    # plain one, which is what `Enumerable#to_a` builds.
    if self.class.equal? Array
      self
    else
      super
    end
  end

  # @frozen
  #: () -> Array
  def to_ary
    self
  end

  # @frozen
  #: () -> bool
  def empty?
    length.equal? 0
  end

  alias size length

  # @frozen
  #: () -> self
  def deconstruct
    self
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def any? pattern = no_pat = true
    i = 0
    if !no_pat
      warn "given block not used" if block_given?
      until i >= length
        return true if pattern === self[i]
        i = i.saturating_succ
      end
    elsif block_given?
      until i >= length
        return true if yield self[i]
        i = i.saturating_succ
      end
    else
      until i >= length
        return true if self[i]
        i = i.saturating_succ
      end
    end
    false
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> untyped
  def find ifnone = nil
    return to_enum(:find, ifnone) unless block_given?
    i = 0
    while i < length
      el = self[i]
      return el if yield(el)
      i = i.saturating_succ
    end
    ifnone.nil? ? nil : ifnone.call
  end

  alias detect find

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> untyped
  def rfind ifnone = nil
    return to_enum(:rfind, ifnone) unless block_given?
    i = length - 1
    while i >= 0
      i = length - 1 if i >= length
      break if i < 0
      el = self[i]
      return el if yield(el)
      i -= 1
    end
    ifnone.nil? ? nil : ifnone.call
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def map
    return to_enum(:map) { size } unless block_given?
    out = []
    i = 0
    until i >= length
      out << yield(self[i])
      i = i.saturating_succ
    end
    out
  end

  alias collect map

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def map!
    return to_enum(:map!) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    i = 0
    until i >= length
      self[i] = yield self[i]
      i = i.saturating_succ
    end
    self
  end

  alias collect! map!

  #: (Array) -> Array
  def + other
    other = Primitive.coerce_to(other, :array)
    out = []
    i = 0
    until i >= length
      out << self[i]
      i = i.saturating_succ
    end
    i = 0
    until i >= other.length
      out << other[i]
      i = i.saturating_succ
    end
    out
  end

  # Small arrays are scanned with `eql?`, larger ones go through a Set, the same
  # split CRuby makes, so which of `hash` and `eql?` gets called matches too.
  #: (Array) -> Array
  def - other
    other = Primitive.coerce_to(other, :array)
    out = []
    i = 0
    if length <= 16 || other.length <= 16
      until i >= length
        item = self[i]
        found = false
        j = 0
        until found || j >= other.length
          found = item.equal?(other[j]) || item.eql?(other[j])
          j = j.saturating_succ
        end
        out << item unless found
        i = i.saturating_succ
      end
    else
      seen = Set.new
      until i >= other.length
        seen.add(other[i])
        i = i.saturating_succ
      end
      i = 0
      until i >= length
        out << self[i] unless seen.include?(self[i])
        i = i.saturating_succ
      end
    end
    out
  end

  #: (Array) -> Array
  def & other
    other = Primitive.coerce_to(other, :array)
    out = []
    seen = Set.new
    i = 0
    until i >= other.length
      seen.add(other[i])
      i = i.saturating_succ
    end
    i = 0
    until i >= length
      item = self[i]
      out << item if seen.delete?(item)
      i = i.saturating_succ
    end
    out
  end

  #: (Array) -> Array
  def | other
    union other
  end

  # @frozen
  #: (*Array) -> Array
  def union *others
    arys = [self]
    i = 0
    while i < others.length
      arys << Primitive.coerce_to(others[i], :array)
      i = i.saturating_succ
    end
    out = []
    seen = Set.new
    i = 0
    while i < arys.length
      ary = arys[i]
      j = 0
      while j < ary.length
        item = ary[j]
        out << item if seen.add?(item)
        j = j.saturating_succ
      end
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (*Array) -> Array
  def difference *others
    out = self[0, length]
    i = 0
    while i < others.length
      out = out - others[i]
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (*Array) -> Array
  def intersection *others
    out = self[0, length]
    i = 0
    while i < others.length
      out = out & others[i]
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (Array) -> bool
  def intersect? other
    other = Primitive.coerce_to(other, :array)
    return false if length == 0 || other.length == 0
    if length <= 16 && other.length <= 16
      i = 0
      while i < length
        item = self[i]
        j = 0
        while j < other.length
          return true if item.equal?(other[j]) || item.eql?(other[j])
          j = j.saturating_succ
        end
        i = i.saturating_succ
      end
      return false
    end

    shorter, longer = length > other.length ? [other, self] : [self, other]
    seen = Set.new
    i = 0
    while i < shorter.length
      seen.add(shorter[i])
      i = i.saturating_succ
    end
    i = 0
    while i < longer.length
      return true if seen.include?(longer[i])
      i = i.saturating_succ
    end
    false
  end

  # @frozen
  #: (untyped) -> Array?
  def assoc key
    i = 0
    while i < length
      item = self[i]
      arr = Primitive.rb_builtin_is_array(item) ? item : Array.try_convert(item)
      if arr && arr.length > 0 && arr[0] == key
        return arr
      end
      i = i.saturating_succ
    end
    nil
  end

  # @frozen
  #: (untyped) -> Array?
  def rassoc value
    i = 0
    while i < length
      item = self[i]
      arr = Primitive.rb_builtin_is_array(item) ? item : Array.try_convert(item)
      if arr && arr.length > 1 && arr[1] == value
        return arr
      end
      i = i.saturating_succ
    end
    nil
  end

  # Gathered first, so `a.concat(a, a)` appends `a` as it was before the call.
  # @frozen
  #: (*Array) -> Array
  def concat *others
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    items = []
    i = 0
    until i >= others.length
      part = Primitive.coerce_to(others[i], :array)
      j = 0
      until j >= part.length
        items << part[j]
        j = j.saturating_succ
      end
      i = i.saturating_succ
    end
    i = 0
    until i >= items.length
      self << items[i]
      i = i.saturating_succ
    end
    self
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal?(other)
    unless Primitive.rb_builtin_is_array(other)
      return false unless Primitive.rb_respond_to(other, :to_ary)
      return other == self ? true : false
    end
    return false unless length == other.length
    return true unless Primitive.rb_recursion_push(:==, self, other)
    begin
      i = 0
      until i >= length
        a = self[i]
        b = other[i]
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
    return false unless Primitive.rb_builtin_is_array(other)
    return false unless length == other.length
    return true unless Primitive.rb_recursion_push(:eql?, self, other)
    begin
      i = 0
      until i >= length
        a = self[i]
        b = other[i]
        return false unless a.equal?(b) || a.eql?(b)
        i = i.saturating_succ
      end
      true
    ensure
      Primitive.rb_recursion_pop(:eql?, self, other)
    end
  end

  # @frozen
  #: (untyped) -> Integer?
  def <=> other
    unless Primitive.rb_builtin_is_array(other)
      return nil unless Primitive.rb_respond_to(other, :to_ary)
      converted = other.to_ary
      return nil if converted.nil?
      unless Primitive.rb_builtin_is_array(converted)
        raise TypeError, "can't convert #{other.class} to Array (#{other.class}#to_ary gives #{converted.class})"
      end
      other = converted
    end
    return 0 unless Primitive.rb_recursion_push(:<=>, self, other)
    begin
      i = 0
      until i >= length || i >= other.length
        cmp = self[i] <=> other[i]
        return cmp unless cmp == 0
        i = i.saturating_succ
      end
      length <=> other.length
    ensure
      Primitive.rb_recursion_pop(:<=>, self, other)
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
      h = Primitive.rb_hash_start(length)
      i = 0
      until i >= length
        eh = self[i].hash
        if !eh.is_a?(Integer) && eh.respond_to?(:to_int)
          eh = eh.to_int
        end
        h = Primitive.rb_hash_uint(h, eh)
        i = i.saturating_succ
      end
      h
    ensure
      Primitive.rb_catch_pop if outer
      Primitive.rb_recursion_pop(:hash, self, nil)
    end
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> (Integer? | Enumerator)
  def index *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    i = 0
    if args.size == 1
      warn "warning: given block not used" if block_given?
      obj = args[0]
      until i >= length
        item = self[i]
        return i if item.equal?(obj) || item == obj
        i = i.saturating_succ
      end
    else
      return to_enum(:index) unless block_given?
      until i >= length
        return i if yield(self[i])
        i = i.saturating_succ
      end
    end
    nil
  end

  alias find_index index

  # @frozen
  #: () -> Array
  def clear
    Primitive.rb_ary_set_len(self, 0)
  end

  # @frozen
  #: () -> Array
  def compact
    out = []
    i = 0
    until i >= length
      item = self[i]
      out << item unless item.nil?
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: () -> Array?
  def compact!
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    i = 0
    w = 0
    while i < length
      item = self[i]
      unless item.nil?
        self[w] = item if w != i
        w = w.saturating_succ
      end
      i = i.saturating_succ
    end
    return nil if w == length
    Primitive.rb_ary_set_len self, w
    self
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> Array
  def uniq
    out = []
    seen = Set.new
    i = 0
    while i < length
      item = self[i]
      out << item if seen.add?(block_given? ? yield(item) : item)
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> Array?
  def uniq!
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    seen = Set.new
    i = 0
    w = 0
    while i < length
      item = self[i]
      if seen.add?(block_given? ? yield(item) : item)
        self[w] = item if w != i
        w = w.saturating_succ
      end
      i = i.saturating_succ
    end
    return nil if w == length
    Primitive.rb_ary_set_len self, w
    self
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array? | Enumerator)
  def reject!
    return to_enum(:reject!) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    i = 0
    w = 0
    changed = false
    begin
      while i < length
        item = self[i]
        if yield item
          changed = true
        else
          self[w] = item if w != i
          w = w.saturating_succ
        end
        i = i.saturating_succ
      end
    ensure
      if w != i
        while i < length
          self[w] = self[i]
          w = w.saturating_succ
          i = i.saturating_succ
        end
        Primitive.rb_ary_set_len self, w
      end
    end
    changed ? self : nil
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def delete_if
    return to_enum(:delete_if) { size } unless block_given?
    reject! { |item| yield item }
    self
  end

  # @frozen
  #: (Array) -> Array
  def replace other
    other = Primitive.coerce_to(other, :array)
    Primitive.rb_ary_set_len self, 0
    concat other
    self
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> Integer } -> self
  def sort! &block
    replace(sort(&block))
  end

  # @frozen
  #: (*untyped) -> Array
  def push *items
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    i = 0
    until i >= items.length
      self << items[i]
      i = i.saturating_succ
    end
    self
  end

  alias append push
  alias prepend unshift

  # @frozen
  #: (?untyped) -> String
  def join sep = nil
    if sep.nil?
      if !$,.nil?
        warn "warning: $, is set to non-nil value"
        sep = Primitive.coerce_to($,, :str)
      else
        sep = ""
      end
      return +"" if empty?
    else
      return +"" if empty?
      sep = Primitive.coerce_to(sep, :str)
    end

    # The same walk as `inspect`: explicit stacks, so a nested array joins in
    # place, and a `seen` set each frame leaves on its way out — the same array
    # twice over is fine, a cycle is not.
    seen = Set.new.compare_by_identity
    seen.add(self)
    arys = [self]
    idxs = [0]
    out = +""
    until arys.length.equal? 0
      top = arys.length.pred
      ary = arys[top]
      idx = idxs[top]
      if idx < ary.length
        idxs[top] = idx.saturating_succ
        out << sep if idx > 0
        item = ary[idx]
        if item.is_a?(String)
          out << item
        elsif item.is_a?(Array)
          raise ArgumentError, "recursive array join" if seen.include?(item)
          seen.add(item)
          arys << item
          idxs << 0
        elsif (str = String.try_convert(item))
          out << str
        elsif (sub = Array.try_convert(item))
          raise ArgumentError, "recursive array join" if seen.include?(sub)
          seen.add(sub)
          arys << sub
          idxs << 0
        else
          out << item.to_s
        end
      else
        seen.delete(ary)
        arys.pop
        idxs.pop
      end
    end
    out
  end

  # @frozen
  #: () -> String
  def inspect
    # Each open Array holds a guard entry, the same one `Hash#inspect` checks, so a
    # cycle through either is caught. `arys` is the guard's stack order.
    return "[...]" unless Primitive.rb_recursion_push(:inspect, self, nil)
    arys = [self]
    idxs = [0]
    out = "["
    begin
      until arys.length.equal? 0
        top = arys.length.pred
        ary = arys[top]
        idx = idxs[top]
        if idx < ary.length
          idxs[top] = idx.saturating_succ
          out = out + ", " if idx > 0
          item = ary[idx]
          if item.is_a?(Array)
            if Primitive.rb_recursion_push(:inspect, item, nil)
              arys << item
              idxs << 0
              out = out + "["
            else
              out = out + "[...]"
            end
          else
            s = item.inspect
            s = s.to_s unless Primitive.rb_builtin_is_string(s)
            s = Kernel.instance_method(:to_s).bind_call(s) unless Primitive.rb_builtin_is_string(s)
            out = out + s
          end
        else
          out = out + "]"
          Primitive.rb_recursion_pop(:inspect, ary, nil)
          arys.pop
          idxs.pop
        end
      end
    ensure
      # Only a raise leaves Arrays open.
      until arys.length.equal? 0
        Primitive.rb_recursion_pop(:inspect, arys.pop, nil)
      end
    end
    out
  end

  alias to_s inspect

  # @frozen
  #: () -> Hash[untyped, untyped]
  #: () { (untyped) -> [untyped, untyped] } -> Hash[untyped, untyped]
  def to_h
    h = {}
    i = 0
    has_block = block_given?
    until i >= length
      elem = self[i]
      elem = yield elem if has_block
      pair = if Primitive.rb_builtin_is_array(elem)
        elem
      elsif Primitive.rb_respond_to(elem, :to_ary)
        elem.to_ary
      end
      unless Primitive.rb_builtin_is_array(pair)
        raise TypeError, "wrong element type #{elem.class} at #{i} (expected array)"
      end
      unless pair.length.equal?(2)
        raise ArgumentError, "wrong array length at #{i} (expected 2, was #{pair.length})"
      end
      h[pair[0]] = pair[1]
      i = i.saturating_succ
    end
    h
  end

  # @frozen
  #: (*Array[untyped]) -> Array[Array[untyped]]
  #: (*Array[untyped]) { (Array[untyped]) -> void } -> self
  def product *others
    arys = [self]
    i = 0
    until i >= others.length
      other = others[i]
      coerced = if Primitive.rb_builtin_is_array(other)
        other
      else
        sentinel = Object.new
        res = Primitive.rb_check_funcall(other, :to_ary, sentinel)
        res.equal?(sentinel) ? nil : res
      end
      unless Primitive.rb_builtin_is_array(coerced)
        raise TypeError, "no implicit conversion of #{other.class} into Array"
      end
      arys << coerced
      i = i.saturating_succ
    end

    has_block = block_given?
    out = has_block ? nil : []
    total = 1
    j = 0
    until j >= arys.length
      if arys[j].length.equal?(0)
        return has_block ? self : []
      end
      total *= arys[j].length
      j = j.saturating_succ
    end
    unless has_block
      raise RangeError, "too big to product" if total > LONG_MAX
      raise ArgumentError, "array size too big" if total > ARY_MAX_SIZE
    end

    indices = Array.new(arys.length, 0)
    while true
      tuple = []
      k = 0
      until k >= arys.length
        tuple << arys[k][indices[k]]
        k = k.saturating_succ
      end
      if has_block
        yield tuple
      else
        out << tuple
      end

      pos = arys.length - 1
      while pos >= 0
        indices[pos] = indices[pos] + 1
        break if indices[pos] < arys[pos].length
        indices[pos] = 0
        pos -= 1
      end
      break if pos < 0
    end
    has_block ? self : out
  end

  alias slice []

  # @frozen
  #: (Integer) -> untyped
  def at index
    self[Primitive.coerce_to(index, :long)]
  end

  # @frozen
  #: (Integer) -> untyped
  def delete_at index
    pos = Primitive.coerce_to(index, :long)
    len = length
    pos += len if pos < 0
    return nil if pos < 0 || pos >= len
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    item = self[pos]
    self[pos, 1] = []
    item
  end

  # @frozen
  #: (Integer | Range[Integer], ?Integer) -> untyped
  def slice! *args
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    unless args.size == 1 || args.size == 2
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..2)"
    end
    if args.size == 2
      pos = Primitive.coerce_to(args[0], :long)
      count = Primitive.coerce_to(args[1], :long)
    elsif args[0].is_a?(Range)
      bl = range_beg_len(args[0], length, false)
      return nil if bl.nil?
      pos = bl[0]
      count = bl[1]
    else
      return delete_at(args[0])
    end

    len = length
    return nil if count < 0 || pos < -len
    if pos < 0
      pos += len
    elsif pos > len
      return nil
    end
    count = len - pos if pos + count > len
    out = self[pos, count]
    self[pos, count] = [] if count > 0
    out
  end

  # @frozen
  #: (Integer, *untyped) -> self
  def insert index, *items
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    pos = Primitive.coerce_to(index, :long)
    return self if items.empty?
    len = length
    if pos == -1
      pos = len
    elsif pos < 0
      raise IndexError, "index #{pos} too small for array; minimum: #{-len - 1}" if pos < -len - 1
      pos += len + 1
    end
    self[pos, 0] = items
    self
  end

  # `fill(obj, start = nil, length = nil)`, or `fill(start = nil, length = nil) { |i| ... }`.
  # A range or length past the end grows the array.
  # @frozen
  #: (untyped, ?Integer?, ?Integer?) -> self
  #: (untyped, Range[Integer]) -> self
  #: (?Integer?, ?Integer?) { (Integer) -> untyped } -> self
  #: (Range[Integer]) { (Integer) -> untyped } -> self
  def fill *args
    has_block = block_given?
    if has_block
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..2)" if args.size > 2
    else
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)" if args.empty? || args.size > 3
      item = args.shift
    end

    len = length
    if args.empty?
      beg = 0
      count = len
    elsif args.size == 1 && args[0].is_a?(Range)
      beg, count = range_beg_len(args[0], len, true)
    else
      beg = args[0].nil? ? 0 : Primitive.coerce_to(args[0], :long)
      if beg < 0
        beg += len
        beg = 0 if beg < 0
      end
      count = args[1].nil? ? len - beg : Primitive.coerce_to(args[1], :long)
    end

    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    return self if count < 0
    raise ArgumentError, "argument too big" if beg >= ARY_MAX_SIZE || count > ARY_MAX_SIZE - beg
    fin = beg + count
    self[fin - 1] = nil if fin > len

    i = beg
    if has_block
      while i < fin
        value = yield i
        break if i >= length
        self[i] = value
        i = i.saturating_succ
      end
    else
      while i < fin
        self[i] = item
        i = i.saturating_succ
      end
    end
    self
  end

  # @frozen
  #: (?Integer) -> Array
  def rotate count = 1
    count = Primitive.coerce_to(count, :long)
    out = []
    len = length
    return out if len == 0
    start = count % len
    i = start
    while i < len
      out << self[i]
      i = i.saturating_succ
    end
    i = 0
    while i < start
      out << self[i]
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (?Integer) -> self
  def rotate! count = 1
    count = Primitive.coerce_to(count, :long)
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    replace rotate(count)
  end

  # @frozen
  #: (Integer, *untyped) -> untyped
  def dig index, *rest
    item = self[index]
    return item if rest.empty? || item.nil?
    raise TypeError, "#{item.class} does not have #dig method" unless Primitive.rb_respond_to(item, :dig)
    item.dig(*rest)
  end

  # @frozen
  #: (*Integer) ?{ (Integer) -> untyped } -> Array
  def fetch_values *indexes, &block
    out = []
    i = 0
    while i < indexes.length
      out << fetch(indexes[i], &block)
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: () ?{ (Integer) -> void } -> (self | Enumerator)
  def each_index
    return to_enum(:each_index) { size } unless block_given?
    i = 0
    while i < length
      yield i
      i = i.saturating_succ
    end
    self
  end

  # @frozen
  #: (Integer) -> Array
  def drop n
    n = Primitive.coerce_to(n, :long)
    raise ArgumentError, "attempt to drop negative size" if n < 0
    self[n, length] || []
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def drop_while
    return to_enum(:drop_while) unless block_given?
    i = 0
    i = i.saturating_succ while i < length && yield(self[i])
    self[i, length]
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def take_while
    return to_enum(:take_while) unless block_given?
    i = 0
    i = i.saturating_succ while i < length && yield(self[i])
    self[0, i]
  end

  # @frozen
  #: (?Integer?) ?{ (untyped) -> void } -> (nil | Enumerator)
  def cycle n = nil
    unless block_given?
      return to_enum(:cycle, n) do
        if n.nil?
          length == 0 ? 0 : Float::INFINITY
        else
          count = Primitive.coerce_to(n, :long)
          count <= 0 ? 0 : length * count
        end
      end
    end
    unless n.nil?
      n = Primitive.coerce_to(n, :long)
      return nil if n <= 0
    end
    while length > 0 && (n.nil? || n > 0)
      i = 0
      while i < length
        yield self[i]
        i = i.saturating_succ
      end
      n -= 1 unless n.nil?
    end
    nil
  end

  # If the block raises, the elements it hasn't reached yet stay.
  # @frozen
  #: () ?{ (untyped) -> boolish } -> (self? | Enumerator)
  def select!
    return to_enum(:select!) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    i = 0
    w = 0
    begin
      while i < length
        item = self[i]
        if yield item
          self[w] = item if w != i
          w = w.saturating_succ
        end
        i = i.saturating_succ
      end
    ensure
      len = length
      if w < len && w < i
        tail = i < len ? len - i : 0
        j = 0
        while j < tail
          self[w + j] = self[i + j]
          j = j.saturating_succ
        end
        Primitive.rb_ary_set_len self, w + tail
      end
    end
    i == w ? nil : self
  end

  alias filter! select!

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (self | Enumerator)
  def keep_if
    return to_enum(:keep_if) { size } unless block_given?
    select! { |item| yield item }
    self
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (self | Enumerator)
  def sort_by!
    return to_enum(:sort_by!) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    replace(sort_by { |item| yield item })
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> (Integer? | Enumerator)
  def rindex *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    i = length
    if args.size == 1
      warn "warning: given block not used" if block_given?
      obj = args[0]
      while i > 0
        i -= 1
        item = self[i]
        return i if item.equal?(obj) || item == obj
        i = length if i > length
      end
    else
      return to_enum(:rindex) unless block_given?
      while i > 0
        i -= 1
        return i if yield(self[i])
        i = length if i > length
      end
    end
    nil
  end

  # The block either finds the first element it is true for, or returns a
  # number steering toward an element it is zero for.
  # @frozen
  #: () ?{ (untyped) -> (Numeric | bool | nil) } -> (Integer? | Enumerator)
  def bsearch_index
    return to_enum(:bsearch_index) unless block_given?
    low = 0
    high = length
    satisfied = false
    while low < high
      mid = low + (high - low) / 2
      v = yield self[mid]
      if v.equal?(true)
        satisfied = true
        smaller = true
      elsif !v
        smaller = false
      elsif v.is_a?(Numeric)
        cmp = v <=> 0
        raise ArgumentError, "comparison of #{v.class} with 0 failed" if cmp.nil?
        return mid if cmp == 0
        smaller = cmp < 0
      else
        raise TypeError, "wrong argument type #{v.class} (must be numeric, true, false or nil)"
      end
      if smaller
        high = mid
      else
        low = mid + 1
      end
    end
    satisfied ? low : nil
  end

  # @frozen
  #: () ?{ (untyped) -> (Numeric | bool | nil) } -> untyped
  def bsearch
    return to_enum(:bsearch) unless block_given?
    i = bsearch_index { |item| yield item }
    i.nil? ? nil : self[i]
  end

  # @frozen
  #: (*untyped) -> Array[Array[untyped]]
  #: (*untyped) { (Array[untyped]) -> void } -> nil
  def zip *others
    len = length
    cols = []
    i = 0
    while i < others.length
      cols << zip_take(others[i], len)
      i = i.saturating_succ
    end

    out = block_given? ? nil : []
    i = 0
    while i < len
      tuple = [self[i]]
      j = 0
      while j < cols.length
        tuple << cols[j][i]
        j = j.saturating_succ
      end
      if out.nil?
        yield tuple
      else
        out << tuple
      end
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: () -> Array[Array[untyped]]
  def transpose
    out = []
    width = nil
    i = 0
    while i < length
      row = Primitive.coerce_to(self[i], :array)
      if width.nil?
        width = row.length
        width.times { out << [] }
      elsif row.length != width
        raise IndexError, "element size differs (#{row.length} should be #{width})"
      end
      j = 0
      while j < width
        out[j] << row[j]
        j = j.saturating_succ
      end
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> Integer } -> [untyped, untyped]
  def minmax &block
    [min(&block), max(&block)]
  end

  # Each of these walks index tuples over a copy of self, so the block changing
  # self doesn't change what gets yielded. Tuples come out in lexicographic order.
  # @frozen
  #: (?Integer?) ?{ (Array[untyped]) -> void } -> (self | Enumerator)
  def permutation r = nil
    unless block_given?
      return to_enum(:permutation, r) do
        k = r.nil? ? length : Primitive.coerce_to(r, :long)
        descending_factorial(length, k)
      end
    end
    n = length
    r = r.nil? ? n : Primitive.coerce_to(r, :long)
    if r < 0 || r > n
      # nothing to yield
    elsif r == 0
      yield []
    elsif r == 1
      i = 0
      while i < length
        yield [self[i]]
        i = i.saturating_succ
      end
    else
      items = self[0, n]
      used = Array.new(n, false)
      picks = Array.new(r, -1)
      d = 0
      while d >= 0
        used[picks[d]] = false if picks[d] >= 0
        j = picks[d] + 1
        j = j.saturating_succ while j < n && used[j]
        if j >= n
          picks[d] = -1
          d -= 1
          next
        end
        picks[d] = j
        used[j] = true
        if d == r - 1
          yield picks_of(items, picks)
        else
          d = d.saturating_succ
        end
      end
    end
    self
  end

  # @frozen
  #: (Integer) ?{ (Array[untyped]) -> void } -> (self | Enumerator)
  def combination k
    unless block_given?
      return to_enum(:combination, k) { binomial(length, Primitive.coerce_to(k, :long)) }
    end
    k = Primitive.coerce_to(k, :long)
    n = length
    if k == 0
      yield []
    elsif k == 1
      i = 0
      while i < length
        yield [self[i]]
        i = i.saturating_succ
      end
    elsif k > 1 && k <= n
      items = self[0, n]
      picks = Array.new(k) { |i| i }
      while true
        yield picks_of(items, picks)
        i = k - 1
        i -= 1 while i >= 0 && picks[i] == n - k + i
        break if i < 0
        picks[i] += 1
        j = i + 1
        while j < k
          picks[j] = picks[j - 1] + 1
          j = j.saturating_succ
        end
      end
    end
    self
  end

  # @frozen
  #: (Integer) ?{ (Array[untyped]) -> void } -> (self | Enumerator)
  def repeated_permutation r
    unless block_given?
      return to_enum(:repeated_permutation, r) do
        k = Primitive.coerce_to(r, :long)
        k < 0 ? 0 : length**k
      end
    end
    r = Primitive.coerce_to(r, :long)
    n = length
    if r == 0
      yield []
    elsif r == 1
      i = 0
      while i < length
        yield [self[i]]
        i = i.saturating_succ
      end
    elsif r > 1 && n > 0
      items = self[0, n]
      picks = Array.new(r, 0)
      while true
        yield picks_of(items, picks)
        i = r - 1
        i -= 1 while i >= 0 && picks[i] == n - 1
        break if i < 0
        picks[i] += 1
        j = i + 1
        while j < r
          picks[j] = 0
          j = j.saturating_succ
        end
      end
    end
    self
  end

  # @frozen
  #: (Integer) ?{ (Array[untyped]) -> void } -> (self | Enumerator)
  def repeated_combination k
    unless block_given?
      return to_enum(:repeated_combination, k) do
        m = Primitive.coerce_to(k, :long)
        m == 0 ? 1 : binomial(length + m - 1, m)
      end
    end
    k = Primitive.coerce_to(k, :long)
    n = length
    if k == 0
      yield []
    elsif k == 1
      i = 0
      while i < length
        yield [self[i]]
        i = i.saturating_succ
      end
    elsif k > 1 && n > 0
      items = self[0, n]
      picks = Array.new(k, 0)
      while true
        yield picks_of(items, picks)
        i = k - 1
        i -= 1 while i >= 0 && picks[i] == n - 1
        break if i < 0
        picks[i] += 1
        j = i + 1
        while j < k
          picks[j] = picks[i]
          j = j.saturating_succ
        end
      end
    end
    self
  end

  # The same draws in the same order as CRuby, so a seeded generator picks the
  # same elements.
  # @frozen
  #: (?Integer, ?random: untyped) -> untyped
  def sample n = single = true, random: Random
    len = length
    return self[len < 2 ? 0 : rand_upto(random, len)] if single

    n = Primitive.coerce_to(n, :long)
    raise ArgumentError, "negative sample number" if n < 0
    n = len if n > len
    if n <= 10
      rnds = []
      i = 0
      while i < n
        rnds << rand_upto(random, len - i)
        i = i.saturating_succ
      end
      drawn_len = len
      len = length
      if len < drawn_len
        i = 0
        while i < n
          return [] if rnds[i] >= len - i
          i = i.saturating_succ
        end
      end
      n = len if n > len
      case n
      when 0
        return []
      when 1
        return [self[rnds[0]]]
      when 2
        i = rnds[0]
        j = rnds[1]
        j += 1 if j >= i
        return [self[i], self[j]]
      when 3
        i = rnds[0]
        j = rnds[1]
        k = rnds[2]
        lo = j
        hi = i
        if j >= i
          lo = i
          j += 1
          hi = j
        end
        if k >= lo
          k += 1
          k += 1 if k >= hi
        end
        return [self[i], self[j], self[k]]
      end

      # Each draw counts among the indexes not taken yet; walking the taken ones
      # in order turns it into a real index.
      sorted = [rnds[0]]
      out = [self[rnds[0]]]
      i = 1
      while i < n
        k = rnds[i]
        j = 0
        while j < i && k >= sorted[j]
          k += 1
          j = j.saturating_succ
        end
        sorted.insert(j, k)
        out << self[k]
        i = i.saturating_succ
      end
      return out
    end

    memo_threshold = if len < 2560
      len / 128
    elsif len < 5120
      len / 64
    elsif len < 10240
      len / 32
    else
      len / 16
    end
    if n <= memo_threshold / 2
      # A Fisher-Yates over indexes, with only the swapped slots remembered.
      picks = []
      max_idx = 0
      i = 0
      while i < n
        r = rand_upto(random, len - i) + i
        picks << r
        max_idx = r if r > max_idx
        i = i.saturating_succ
      end
      len = length
      if len <= max_idx
        n = 0
      elsif n > len
        n = len
      end
      swapped = {}
      out = []
      i = 0
      while i < n
        j = picks[i]
        from_i = swapped.fetch(i, i)
        from_j = swapped.fetch(j, j)
        swapped[j] = from_i
        out << self[from_j]
        i = i.saturating_succ
      end
      out
    else
      out = self[0, len]
      i = 0
      while i < n
        j = rand_upto(random, len - i) + i
        tmp = out[j]
        out[j] = out[i]
        out[i] = tmp
        i = i.saturating_succ
      end
      Primitive.rb_ary_set_len out, n
      out
    end
  end

  # @frozen
  #: (?random: untyped) -> self
  def shuffle! random: Random
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    len = length
    i = len
    while i > 1
      j = rand_upto(random, i)
      raise RuntimeError, "modified during shuffle" unless len == length
      i -= 1
      tmp = self[i]
      self[i] = self[j]
      self[j] = tmp
    end
    self
  end

  # @frozen
  #: (?random: untyped) -> Array
  def shuffle random: Random
    self[0, length].shuffle!(random: random)
  end

  private

  ARY_MAX_SIZE = (1 << 60) - 1
  LONG_MAX = (1 << 63) - 1
  private_constant :ARY_MAX_SIZE, :LONG_MAX

  # @frozen
  #: (Array, Array[Integer]) -> Array
  def picks_of items, picks
    out = []
    i = 0
    while i < picks.length
      out << items[picks[i]]
      i = i.saturating_succ
    end
    out
  end

  # An Integer in `0...max` from `rng`: drawn straight from the generator for
  # `Random` and its instances, otherwise whatever its public `rand(max)`
  # returns, range-checked.
  # @frozen
  #: (untyped, Integer) -> Integer
  def rand_upto rng, max
    return Primitive.rb_random_ulong_limited(rng, max - 1) if rng.equal?(Random) || rng.is_a?(Random)
    v = Primitive.coerce_to(rng.rand(max), :long)
    raise RangeError, "random number too small #{v}" if v < 0
    raise RangeError, "random number too big #{v}" if v >= max
    v
  end

  # n * (n - 1) * ... for k factors: how many k-permutations n elements have.
  # @frozen
  #: (Integer, Integer) -> Integer
  def descending_factorial n, k
    return 0 if k < 0 || k > n
    out = 1
    while k > 0
      out *= n
      n -= 1
      k -= 1
    end
    out
  end

  # @frozen
  #: (Integer, Integer) -> Integer
  def binomial n, k
    k = n - k if k * 2 > n
    return 0 if k < 0
    out = 1
    i = 1
    while i <= k
      out = out * (n - k + i) / i
      i = i.saturating_succ
    end
    out
  end

  # `[start, length]` for `range` over `len` elements, or nil when it starts out of
  # bounds. `fill` passes `grow`: out of bounds raises, and the end is not clipped.
  # @frozen
  #: (Range[Integer], Integer, bool) -> Array[Integer]?
  def range_beg_len range, len, grow
    first = range.begin
    last = range.end
    beg = first.nil? ? 0 : Primitive.coerce_to(first, :long)
    fin = last.nil? ? -1 : Primitive.coerce_to(last, :long)
    if beg < 0
      beg += len
      if beg < 0
        raise RangeError, "#{range.inspect} out of range" if grow
        return nil
      end
    end
    fin += len if fin < 0
    fin = fin.saturating_succ if last.nil? || !range.exclude_end?
    unless grow
      return nil if beg > len
      fin = len if fin > len
    end
    count = fin - beg
    [beg, count < 0 ? 0 : count]
  end

  # Up to `n` of `obj`'s elements for `zip`: an Array as is, anything else through
  # `each`, stopping after `n` so an endless enumerator works.
  # @frozen
  #: (untyped, Integer) -> Array
  def zip_take obj, n
    ary = Array.try_convert(obj)
    return ary unless ary.nil?
    raise TypeError, "wrong argument type #{obj.class} (must respond to :each)" unless Primitive.rb_respond_to(obj, :each)
    out = []
    return out if n == 0
    obj.each do |*vals|
      out << (vals.length <= 1 ? vals[0] : vals)
      break if out.length >= n
    end
    out
  end

  # @frozen
  #: (Array) -> self
  def initialize_copy orig
    return self if equal? orig
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    raise TypeError, "initialize_copy should take same class object" unless self.class.equal? orig.class
    replace orig
  end

  # Appends `ary`'s elements to `out`, opening nested Arrays `depth` levels down,
  # or every level when it is negative.
  # @frozen
  #: (Array, Array, Integer) -> bool
  def flatten_into out, ary, depth
    if depth == 0
      out.concat(ary)
      return false
    end
    raise ArgumentError, "tried to flatten recursive array" unless Primitive.rb_recursion_push(:flatten, ary, nil)
    modified = false
    begin
      i = 0
      until i >= ary.length
        item = ary[i]
        nested = if Primitive.rb_builtin_is_array(item)
          item
        else
          sentinel = Object.new
          conv = Primitive.rb_check_funcall(item, :to_ary, sentinel)
          if conv.equal?(sentinel) || conv.nil?
            nil
          elsif Primitive.rb_builtin_is_array(conv)
            conv
          else
            raise TypeError, "can't convert #{item.class} to Array (#{item.class}#to_ary gives #{conv.class})"
          end
        end
        if Primitive.rb_builtin_is_array(nested)
          modified = true
          flatten_into out, nested, depth - 1
        else
          out << item
        end
        i = i.saturating_succ
      end
      modified
    ensure
      Primitive.rb_recursion_pop(:flatten, ary, nil)
    end
  end

  # @frozen
  #: (*(Integer | Range[Integer])) -> Array[untyped]
  # @frozen
  #: (?untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  public def max n = nil, &block
    super
  end

  # @frozen
  #: (?untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  public def min n = nil, &block
    super
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> untyped } -> untyped
  public def sum init = 0
    # CRuby's ary_sum: Integers and Rationals add exactly; from the first Float
    # on, numbers add with Kahan-Babuska compensation, which keeps a small term
    # that a large one cancelling out would otherwise take with it; anything
    # else drops back to plain +.
    v = init
    float = v.is_a?(Float)
    f = float ? v : 0.0
    c = 0.0
    has_block = block_given?
    i = 0
    while i < length
      e = has_block ? yield(self[i]) : self[i]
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
        # As CRuby does, the compensation so far is dropped here.
        float = false
        v = f + e
      end
      i = i.saturating_succ
    end
    float ? f + c : v
  end

  # @frozen
  #: (*(Integer | Range[Integer])) -> Array[untyped]
  public def values_at *selectors
    out = []
    len = length
    selectors.each do |sel|
      if sel.is_a?(Range)
        beg = sel.begin.nil? ? 0 : Primitive.coerce_to(sel.begin, :long)
        beg += len if beg < 0
        raise RangeError, "#{sel} out of range" if beg < 0
        fin = sel.end.nil? ? len - 1 : Primitive.coerce_to(sel.end, :long)
        fin += len if fin < 0 && !sel.end.nil?
        fin -= 1 if sel.exclude_end? && !sel.end.nil?
        k = beg
        while k <= fin
          out << (k < len ? self[k] : nil)
          k += 1
        end
      else
        out << self[Primitive.coerce_to(sel, :long)]
      end
    end
    out
  end

  # @frozen
  #: (untyped) -> Array?
  private def __slice_aseq__ aseq
    step = aseq.step.nil? ? 1 : Primitive.coerce_to(aseq.step, :long)
    raise ArgumentError, "slice step cannot be zero" if step == 0
    b = aseq.begin
    e = aseq.end
    excl = aseq.exclude_end?

    if step < 0
      if excl && !e.nil?
        e = Primitive.coerce_to(e, :long) + 1
        excl = false
      end
      b, e = e, b
    end

    n = length
    has_beg = !b.nil?
    has_end = !e.nil?
    beg = has_beg ? Primitive.coerce_to(b, :long) : 0
    fin = has_end ? Primitive.coerce_to(e, :long) : -1

    beg += n if beg < 0
    fin += n if has_end && fin < 0
    fin = n - 1 unless has_end
    fin -= 1 if excl && has_end

    if step < -1 || step > 1
      raise RangeError, "#{aseq.inspect} out of range" if beg < 0 || beg > n
      rlen = fin >= beg ? fin - beg + 1 : 0
      raise RangeError, "#{aseq.inspect} out of range" if rlen > n
    else
      return nil if beg < 0 || beg > n
      rlen = fin >= beg ? fin - beg + 1 : 0
    end

    max_len = n - beg
    rlen = max_len if rlen > max_len
    return [] if rlen <= 0

    out = []
    if step > 0
      i = beg
      limit = beg + rlen
      while i < limit
        out << self[i]
        i += step
      end
    else
      i = beg + rlen - 1
      while i >= beg
        out << self[i]
        i += step
      end
    end
    out
  end

  # @frozen
  #: (Integer) -> Array
  #: (String) -> String
  public def * arg
    if Primitive.rb_respond_to(arg, :to_str)
      return join(Primitive.coerce_to(arg, :str))
    end
    n = Primitive.coerce_to(arg, :long)
    raise ArgumentError, "negative argument" if n < 0
    res = []
    i = 0
    while i < n
      res.concat(self)
      i += 1
    end
    res
  end
end
