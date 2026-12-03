module RubyVM
  class Shape
    # @frozen
    #: (untyped) -> Shape
    def self.of(obj)
      w = Primitive.rb_shape_word_of(obj)
      new(w[0], w[1], w[2], w[3], w[4], w[5])
    end

    # @frozen
    #: (Integer) -> Shape
    def self.find_by_id(id)
      new(id, nil, nil, nil, nil, nil)
    end

    # @frozen
    #: () -> Shape
    def self.root_shape
      find_by_id(0)
    end

    # How many more shapes the tree can hold. The tree never shrinks, so a test that
    # cares about running out reads this before and after.
    # @frozen
    #: () -> Integer
    def self.shapes_available
      t = Primitive.rb_shape_tree_info
      t[1] - t[0]
    end

    # @frozen
    #: (Integer, Symbol?, Integer?, bool?, bool?, bool?) -> void
    def initialize(id, storage, capacity, frozen, complex, has_object_id)
      @id = id
      @storage = storage
      @capacity = capacity
      @frozen = frozen
      @complex = complex
      @has_object_id = has_object_id

      n = Primitive.rb_shape_node(id)
      @edge_name = n[0]
      @parent_id = n[1]
      @field_count = n[2]
      @bound_types = n[3]
      @bound_type = n[4]
    end

    # @frozen
    #: () -> Integer
    def id; @id; end

    # `:embedded`, `:spilled`, `:side_table` or `:none`
    # @frozen
    #: () -> Symbol?
    def storage; @storage; end

    # @frozen
    #: () -> Integer?
    def capacity; @capacity; end

    # @frozen
    #: () -> bool
    def shape_frozen?; @frozen; end

    # @frozen
    #: () -> bool
    def complex?; @complex; end

    # @frozen
    #: () -> bool
    def has_object_id?; @has_object_id; end

    # The ivar this shape adds to its parent; nil at the root and on a bound-type edge.
    # @frozen
    #: () -> Symbol?
    def edge_name; @edge_name; end

    # The last bound-type node above this shape, where reading the arguments an
    # object of this shape was bound with starts; nil when unbound.
    # @frozen
    #: () -> Integer?
    def bound_types; @bound_types; end

    # What a bound-type edge adds: an Array of atoms, or a class, which is in an
    # Array with `:nil` when it takes nil too; nil on any other shape. A class that
    # has been collected shows as its id.
    # @frozen
    #: () -> untyped
    def bound_type; @bound_type; end

    # How many ivars an object of this shape has. CRuby calls it `next_field_index`.
    # @frozen
    #: () -> Integer
    def field_count; @field_count; end

    # @frozen
    #: () -> Shape?
    def parent
      pid = @parent_id
      if pid.nil?
        nil
      else
        RubyVM::Shape.find_by_id(pid)
      end
    end

    # 0 at the root, so it counts transitions rather than nodes.
    # @frozen
    #: () -> Integer
    def depth
      d = 0
      s = self.parent
      while s
        d = d + 1
        s = s.parent
      end
      d
    end
  end
end
