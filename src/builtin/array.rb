# frozen_string_literal: true
class Array
  # The natives in `src/array.zig`, plus the `to_s` alias below. `[]`, `pop`,
  # `shift` and `delete` answer with an element, so they are `untyped` and
  # contribute no row.
  #
  # @rbs!
  #   def length: () -> Integer
  #   def <<: (untyped) -> Array
  #   def dup: () -> Array
  #   def include?: (untyped) -> bool
  #   def to_s: () -> String

  # @rbs self: Array
  #: () ?{ (untyped) -> void } -> Array
  def each
    i = 0
    until i >= length
      yield self[i]
      i = i.succ
    end
    self
  end

  #: () -> untyped
  def first
    self[0]
  end

  #: () -> bool
  def empty?
    length.equal? 0
  end

  #: () -> String
  def inspect
    seen = Set.new
    seen.add(self)
    stack = [[self, 0]]
    out = "["
    until stack.length.equal? 0
      frame = stack[stack.length.pred]
      ary = frame[0]
      idx = frame[1]
      if idx < ary.length
        frame[1] = idx.succ
        out = out + ", " if idx > 0
        item = ary[idx]
        if item.is_a?(Array)
          if seen.include?(item)
            out = out + "[...]"
          else
            seen.add(item)
            stack << [item, 0]
            out = out + "["
          end
        else
          out = out + item.inspect
        end
      else
        out = out + "]"
        seen.delete(ary)
        stack.pop
      end
    end
    out
  end

  alias to_s inspect
end
