module RubyVM
  class Shape
    def self.of(obj)
      w = Primitive.rb_shape_word_of(obj)
      new(w[0], w[1], w[2], w[3], w[4], w[5])
    end

    def self.find_by_id(id)
      new(id, nil, nil, nil, nil, nil)
    end

    def self.root_shape
      find_by_id(0)
    end

    # How many more shapes the tree can hold. The tree never shrinks, so a test that
    # cares about running out reads this before and after.
    def self.shapes_available
      t = Primitive.rb_shape_tree_info
      t[1] - t[0]
    end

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
    end

    def id; @id; end

    # `:embedded`, `:spilled`, `:side_table` or `:none`
    def storage; @storage; end
    def capacity; @capacity; end

    def shape_frozen?; @frozen; end
    def complex?; @complex; end
    def has_object_id?; @has_object_id; end

    # The ivar this shape adds to its parent; nil at the root.
    def edge_name; @edge_name; end

    # How many ivars an object of this shape has. CRuby calls it `next_field_index`.
    def field_count; @field_count; end

    def parent
      pid = @parent_id
      if pid.nil?
        nil
      else
        RubyVM::Shape.find_by_id(pid)
      end
    end

    # 0 at the root, so it counts transitions rather than nodes.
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
