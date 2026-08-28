module Kernel
  def load path
    Primitive.rb_load_file(path)
  end
end
