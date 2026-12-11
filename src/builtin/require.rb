$LOAD_PATH = []
$LOADED_FEATURES = []

module RubyVM
  module FeatureLoader
    LOADING = {}

    # Features built into the binary, so requiring them is a no-op.
    PROVIDED = Set.new(%w[
      thread thread.rb fiber fiber.rb fiber.so monitor monitor.rb monitor.so
      socket socket.rb socket.so fcntl fcntl.rb fcntl.so
      io/nonblock io/nonblock.rb io/nonblock.so
      io/wait io/wait.rb io/wait.so
      set set.rb enumerator enumerator.so rational rational.so complex complex.so
      ruby2_keywords ruby2_keywords.rb
    ]).freeze

    # @frozen
    #: (String) -> String?
    def self.find_feature_or_file feature
      Primitive.rb_find_feature(feature, false)
    end

    # The file `load` runs for `path`: searched for on `$LOAD_PATH` as named, or
    # nil, in which case `load` takes the path as it is.
    # @frozen
    #: (String) -> String?
    def self.find_file path
      Primitive.rb_find_feature(path, true)
    end

    # @frozen
    #: (String) -> bool
    def self.loaded?(path)
      $LOADED_FEATURES.include?(path)
    end

    # true when this thread now holds `path`, otherwise the thread that does. Only
    # native calls between the read and the write, so no thread switch splits them.
    # @frozen
    #: (String) -> (bool | Thread)
    def self.claim path
      owner = LOADING[path]
      return owner if owner
      LOADING[path] = Thread.current
      true
    end

    # @frozen
    #: (String, Thread) -> bool
    def self.held_by? path, thread
      LOADING[path].equal?(thread)
    end

    # Appended only on success, and only after the body has run: a file that raises
    # never counted as loaded.
    # @frozen
    #: (String) -> void
    def self.finish(path)
      LOADING.delete(path)
      $LOADED_FEATURES << path
    end

    # @frozen
    #: (String) -> void
    def self.abandon(path)
      LOADING.delete(path)
    end

    # Claims `path` for this thread, first waiting out another thread's load of it.
    # false when there's nothing left to load: it finished meanwhile, or this thread
    # is the one loading it.
    # @frozen
    #: (String) -> bool
    def self.acquire path
      owner = claim(path)
      while owner != true
        return false if owner.equal?(Thread.current)
        # What the other thread defines is there once it finishes.
        Thread.pass while held_by?(path, owner)
        return false if loaded?(path)
        owner = claim(path)
      end

      # Finished by another thread between the caller's check and the claim.
      if loaded?(path)
        abandon(path)
        return false
      end
      true
    end

    # Requires the file behind a pending autoload. false when this thread is partway
    # through loading that file itself, so the constant is undefined only for it.
    # @frozen
    #: (String) -> bool
    def self.run_autoload feature
      Primitive.send(TOPLEVEL_BINDING.receiver, :require, feature)
      path = find_feature_or_file(feature)
      path.nil? || !held_by?(path, Thread.current)
    end
  end
end

module Kernel
  #: (String) -> bool
  def require feature
    return Primitive.send(Ractor, :__on_main, :require, File.path(feature).dup) unless Ractor.main?
    # Core defines everything in the stdlib's monitor.rb, which Ruby preloads.
    return false if feature == "monitor" || feature == "monitor.rb"
    path = RubyVM::FeatureLoader.find_feature_or_file(feature)
    if path.nil?
      return false if RubyVM::FeatureLoader::PROVIDED.include?(feature)
      raise Primitive.rb_new_load_error("cannot load such file -- #{feature}", feature)
    end

    return false if RubyVM::FeatureLoader.loaded?(path)
    return false unless RubyVM::FeatureLoader.acquire(path)

    begin
      Primitive.rb_load_file(path)
      RubyVM::FeatureLoader.finish(path)
    ensure
      # A no-op after `finish`; otherwise the load raised or the thread is unwinding.
      RubyVM::FeatureLoader.abandon(path)
    end
    true
  end

  # @frozen
  #: (untyped, untyped) -> nil
  def autoload name, path
    Primitive.rb_autoload(Primitive.rb_caller_cref, name, File.path(path))
  end

  # @frozen
  #: (untyped, ?boolish) -> String?
  def autoload? name, inherit = true
    Primitive.rb_autoload_path(Primitive.rb_caller_cref, name, inherit)
  end

  # @frozen
  #: (untyped, untyped) -> nil
  def autoload_relative name, path
    path = File.path(path)
    iseq = Primitive.rb_caller_iseq
    base = iseq&.absolute_path
    if base.nil?
      raise LoadError, "cannot infer basepath (autoload_relative called without file context)"
    end
    abs = File.expand_path(path, File.expand_path(File.dirname(base)))
    Primitive.rb_autoload(Primitive.rb_caller_cref, name, abs)
  end

  #: (String, ?bool) -> bool
  def load path, wrap = false
    path = File.path(path)
    Primitive.rb_load_file(RubyVM::FeatureLoader.find_file(path) || path)
  end

  #: (String) -> bool
  def require_relative feature
    require Primitive.rb_expand_relative(feature)
  end

  # @frozen
  #: () -> String?
  def __dir__
    iseq = Primitive.rb_caller_iseq
    path = iseq&.absolute_path
    path.nil? ? nil : File.dirname(path)
  end
  module_function :autoload, :autoload?, :autoload_relative, :__dir__
end
