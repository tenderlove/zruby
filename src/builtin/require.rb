$LOAD_PATH = []
$LOADED_FEATURES = []

module RubyVM
  module FeatureLoader
    LOADING = {}

    def self.find_feature_or_file(feature)
      Primitive.rb_find_feature(feature)
    end

    def self.loaded?(path)
      $LOADED_FEATURES.include?(path) || LOADING.include?(path)
    end

    def self.start(path)
      LOADING[path] = true
    end

    # Appended only on success, and only after the body has run: a file that raises
    # never counted as loaded.
    def self.finish(path)
      LOADING.delete(path)
      $LOADED_FEATURES << path
    end

    def self.abandon(path)
      LOADING.delete(path)
    end
  end
end

module Kernel
  def require feature
    path = RubyVM::FeatureLoader.find_feature_or_file(feature)
    if path.nil?
      raise Primitive.rb_new_load_error("cannot load such file -- #{feature}", feature)
    end
    return false if RubyVM::FeatureLoader.loaded?(path)

    RubyVM::FeatureLoader.start(path)
    begin
      Primitive.rb_load_file(path)
    rescue Exception => e
      RubyVM::FeatureLoader.abandon(path)
      raise e
    end
    RubyVM::FeatureLoader.finish(path)
    true
  end

  def load(path)
    Primitive.rb_load_file(path)
  end

  def require_relative feature
    require Primitive.rb_expand_relative(feature)
  end

  def __dir__
    File.dirname(Primitive.rb_caller_iseq.path)
  end
end
