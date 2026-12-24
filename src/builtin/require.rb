$LOAD_PATH = []
$LOADED_FEATURES = []

module RubyVM
  module FeatureLoader
    LOADING = {}
    LOADED_BUILTINS = {}
    @lazy_gems = false

    # Features built into the binary, so requiring them is a no-op.
    PROVIDED = Set.new(%w[
      thread thread.rb fiber fiber.rb fiber.so monitor monitor.rb monitor.so
      io/nonblock io/nonblock.rb io/nonblock.so
      io/wait io/wait.rb io/wait.so
      set set.rb enumerator enumerator.so rational rational.so complex complex.so
      ruby2_keywords ruby2_keywords.rb
    ]).freeze

    LAZY_BUILTINS = {
      "socket" => Primitive.rb_lazy_builtin_index(:socket),
      "socket.rb" => Primitive.rb_lazy_builtin_index(:socket),
      "socket.so" => Primitive.rb_lazy_builtin_index(:socket),
      "fcntl" => Primitive.rb_lazy_builtin_index(:fcntl),
      "fcntl.rb" => Primitive.rb_lazy_builtin_index(:fcntl),
      "fcntl.so" => Primitive.rb_lazy_builtin_index(:fcntl),
      "psych.so" => Primitive.rb_lazy_builtin_index(:"zruby/psych"),
    }.freeze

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
    #: (String | Integer) -> (bool | Thread)
    def self.claim path
      owner = LOADING[path]
      return owner if owner
      LOADING[path] = Thread.current
      true
    end

    # @frozen
    #: (String | Integer, Thread) -> bool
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
    #: (String | Integer) -> void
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
      path = find_feature_or_file(feature) || LAZY_BUILTINS[feature]
      path.nil? || !held_by?(path, Thread.current)
    end

    # @frozen
    #: (Integer) -> bool
    def self.load_lazy_builtin idx
      return false if LOADED_BUILTINS[idx]
      owner = claim(idx)
      while owner != true
        return false if owner.equal?(Thread.current)
        Thread.pass while held_by?(idx, owner)
        return false if LOADED_BUILTINS[idx]
        owner = claim(idx)
      end

      if LOADED_BUILTINS[idx]
        abandon(idx)
        return false
      end

      begin
        Primitive.rb_load_lazy_builtin(idx)
        LOADING.delete(idx)
        LOADED_BUILTINS[idx] = true
      ensure
        abandon(idx)
      end
      true
    end

    # @frozen
    #: (Integer) -> bool
    def self.run_lazy_builtin idx
      load_lazy_builtin(idx)
      !held_by?(idx, Thread.current)
    end

    #: () -> nil
    def self.enable_gems
      @lazy_gems = true
      Object.autoload(:Gem, "rubygems")
      Object.autoload(:RbConfig, "rbconfig")
      ::Kernel.define_method(:gem) do |gem_name, *requirements|
        ::RubyVM::FeatureLoader.load_rubygems
        ::Kernel.instance_method(:gem).bind_call(self, gem_name, *requirements)
      end
      ::Kernel.send(:private, :gem)
      nil
    end

    #: () -> bool
    def self.load_rubygems
      return false unless @lazy_gems
      @lazy_gems = false
      ::Kernel.require("rubygems")
    end
  end
end

class << $LOAD_PATH
  # @frozen
  #: (untyped) -> [Symbol, String]?
  def resolve_feature_path feature
    path = RubyVM::FeatureLoader.find_feature_or_file(File.path(feature))
    return if path.nil?
    [path.end_with?(".rb") ? :rb : :so, path]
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
      idx = RubyVM::FeatureLoader::LAZY_BUILTINS[feature]
      return RubyVM::FeatureLoader.load_lazy_builtin(idx) unless idx.nil?
      return false if RubyVM::FeatureLoader::PROVIDED.include?(feature)
      if RubyVM::FeatureLoader.load_rubygems
        return ::Kernel.instance_method(:require).bind_call(self, feature)
      end
      raise Primitive.rb_new_load_error("cannot load such file -- #{feature}", feature)
    end

    return false if RubyVM::FeatureLoader.loaded?(path)
    return false unless RubyVM::FeatureLoader.acquire(path)

    begin
      Primitive.rb_require_file(path)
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

  #: (untyped, ?untyped) -> bool
  def load path, wrap = false
    path = File.path(path)
    Primitive.rb_load_file(RubyVM::FeatureLoader.find_file(path) || path, wrap, false)
  end

  #: (String) -> bool
  def require_relative feature
    # `self` can define its own `require`, as Bundler does.
    ::Kernel.require(Primitive.rb_expand_relative(feature))
  end

  # @frozen
  #: () -> String?
  def __dir__
    iseq = Primitive.rb_caller_iseq
    path = iseq&.absolute_path
    path.nil? ? nil : File.dirname(path)
  end
  # @frozen
  #: (untyped) -> Pathname
  def Pathname path
    return path if ::Pathname === path
    ::Pathname.new(path)
  end

  module_function :require, :require_relative, :load, :autoload, :autoload?, :autoload_relative, :__dir__, :Pathname
end

Primitive.rb_autoload(Object, :Pathname, Primitive.rb_lazy_builtin_index(:pathname))
Primitive.rb_autoload(Object, :Marshal, Primitive.rb_lazy_builtin_index(:marshal))
socket_idx = Primitive.rb_lazy_builtin_index(:socket)
Primitive.rb_autoload(Object, :SocketError, socket_idx)
Primitive.rb_autoload(Object, :BasicSocket, socket_idx)
Primitive.rb_autoload(Object, :IPSocket, socket_idx)
Primitive.rb_autoload(Object, :TCPSocket, socket_idx)
Primitive.rb_autoload(Object, :TCPServer, socket_idx)
Primitive.rb_autoload(Object, :UDPSocket, socket_idx)
Primitive.rb_autoload(Object, :UNIXSocket, socket_idx)
Primitive.rb_autoload(Object, :UNIXServer, socket_idx)
Primitive.rb_autoload(Object, :Socket, socket_idx)
Primitive.rb_autoload(Object, :Addrinfo, socket_idx)
Primitive.rb_autoload(Object, :Fcntl, Primitive.rb_lazy_builtin_index(:fcntl))

module ZRuby
  Primitive.rb_autoload(self, :Profiler, Primitive.rb_lazy_builtin_index(:"zruby/profiler"))
  Primitive.rb_autoload(self, :JSON, Primitive.rb_lazy_builtin_index(:"zruby/json"))
  Primitive.rb_autoload(self, :Zlib, Primitive.rb_lazy_builtin_index(:"zruby/zlib"))
  Primitive.rb_autoload(self, :OpenSSL, Primitive.rb_lazy_builtin_index(:"zruby/openssl"))
  Primitive.rb_autoload(self, :Prism, Primitive.rb_lazy_builtin_index(:"zruby/prism"))
  Primitive.rb_autoload(self, :IOConsole, Primitive.rb_lazy_builtin_index(:"zruby/io_console"))
  Primitive.rb_autoload(self, :Etc, Primitive.rb_lazy_builtin_index(:"zruby/etc"))
  Primitive.rb_autoload(self, :MkMf, Primitive.rb_lazy_builtin_index(:"zruby/mkmf"))
  Primitive.rb_autoload(self, :Types, Primitive.rb_lazy_builtin_index(:"zruby/types"))
end
