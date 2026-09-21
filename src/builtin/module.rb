class Module
  def define_method name, method = nil, &blk
    if block_given?
      Primitive.rb_define_method self, name, blk, nil
    else
      raise NotImplementedError
    end
  end
end
