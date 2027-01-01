$LOAD_PATH = []
$LOADED_FEATURES = []

module RubyVM
  module FeatureLoader
    # The Thread loading each file.
    LOADING = {}
    # The Queue that threads waiting for a file sleep on, closed when it's done.
    WAITING = {}
    # For each file that an autoload is loading, the constants it has assigned so far,
    # which only the thread loading it can see: the autoload's feature, then module, name,
    # value and location for each.
    AUTOLOADING = {}
    # The loaded feature that each real path was loaded as.
    REAL_PATHS = {}
    Primitive.rb_loading_tables(LOADING, AUTOLOADING)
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
      "coverage" => Primitive.rb_lazy_builtin_index(:coverage),
      "coverage.rb" => Primitive.rb_lazy_builtin_index(:coverage),
      "coverage.so" => Primitive.rb_lazy_builtin_index(:coverage),
      "psych.so" => Primitive.rb_lazy_builtin_index(:"zruby/psych"),
    }.freeze

    # @frozen
    #: (String) -> String?
    def self.find_feature_or_file feature
      feature = File.expand_path(feature) if feature.start_with?("~")
      Primitive.rb_find_feature(feature, false)
    end

    # Whether the Ruby file that `feature` names is loaded, wherever on `$LOAD_PATH` it
    # came from.
    # @frozen
    #: (String) -> bool
    def self.provided? feature
      feature = File.expand_path(feature) if feature.start_with?("~")
      Primitive.rb_feature_loaded(feature)
    end

    # The file `load` runs for `path`: searched for on `$LOAD_PATH` as named, or
    # nil, in which case `load` takes the path as it is.
    # @frozen
    #: (String) -> String?
    def self.find_file path
      path = File.expand_path(path) if path.start_with?("~")
      Primitive.rb_find_feature(path, true)
    end

    # @frozen
    #: (String) -> bool
    def self.loaded?(path)
      return true if $LOADED_FEATURES.include?(path)
      # The same file by another name, through a symlink.
      feature = REAL_PATHS[Primitive.rb_real_path(path)]
      !feature.nil? && $LOADED_FEATURES.include?(feature)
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
      constants = AUTOLOADING[path]
      Primitive.rb_autoload_publish(constants) unless constants.nil?
      $LOADED_FEATURES << path
      after_load(path)
      REAL_PATHS[Primitive.rb_real_path(path)] = path
      release path
    end

    # @frozen
    #: (String | Integer) -> void
    def self.release path
      LOADING.delete(path)
      AUTOLOADING.delete(path)
      WAITING.delete(path)&.close
    end

    # Sleeps until `owner` is done with `path`.
    # @frozen
    #: (String | Integer, Thread) -> void
    def self.wait_for path, owner
      # Another thread may get here at any call, so what counts is what's in the table.
      queue = ::Thread::Queue.new
      WAITING[path] = queue unless WAITING.key?(path)
      queue = WAITING[path]
      queue&.pop if held_by?(path, owner)
    end

    # Some gems choose how to behave by `RUBY_ENGINE`, and treat one they don't
    # know as unsafe. They get patched here, right after the file that does the
    # checking loads and before the rest of the gem asks it. See
    # docs/gem-patches.md before adding one.
    # @frozen
    #: (String) -> void
    def self.after_load(path)
      concurrent_on_cruby if path.end_with?("/concurrent/utility/engine.rb")
    end

    # concurrent-ruby picks `Concurrent::Map`'s backend, its locks and its memory
    # barrier by `on_cruby?` as each file loads. Its fallbacks for an unknown
    # engine warn, and `Concurrent::Map`'s deadlocks when a default proc uses the
    # map, as Active Support's do. zruby's threads are green, so they make the
    # guarantees CRuby's do.
    # @frozen
    #: () -> void
    def self.concurrent_on_cruby
      return unless defined?(::Concurrent::Utility::EngineDetector)
      ::Concurrent::Utility::EngineDetector.define_method(:on_cruby?) { true }
    end

    # @frozen
    #: (String | Integer) -> void
    def self.abandon(path)
      release path if held_by?(path, Thread.current)
    end

    # Claims `path` for this thread, first waiting out another thread's load of it.
    # false when there's nothing left to load: it finished meanwhile, or this thread
    # is the one loading it.
    # @frozen
    #: (String) -> bool
    def self.acquire path
      return false if loaded?(path)
      owner = claim(path)
      while owner != true
        if owner.equal?(Thread.current)
          warn "loading in progress, circular require considered harmful - #{path}", uplevel: 0 if $VERBOSE
          return false
        end
        # What the other thread defines is there once it finishes.
        wait_for path, owner
        return false if loaded?(path)
        owner = claim(path)
      end

      # Finished by another thread between the caller's check and the claim.
      if loaded?(path)
        abandon(path)
        return false
      end
      # This may be another try, after waiting for a thread whose load failed.
      autoload = Primitive.rb_getiv(Thread.current, :__autoload__)
      AUTOLOADING[path] = [autoload[1]] if autoload && path == autoload[0]
      true
    end

    # Requires the file behind a pending autoload. false when this thread is partway
    # through loading that file itself, so the constant is undefined only for it.
    # @frozen
    #: (String) -> bool
    def self.run_autoload feature
      path = find_feature_or_file(feature)
      return false if path && held_by?(path, Thread.current)
      # Tells `acquire` to keep the file's constants to this thread.
      outer = Primitive.rb_getiv(Thread.current, :__autoload__)
      Primitive.rb_setiv(Thread.current, :__autoload__, [path, feature])
      begin
        Primitive.send(TOPLEVEL_BINDING.receiver, :require, feature)
      ensure
        Primitive.rb_setiv(Thread.current, :__autoload__, outer)
      end
      path ||= LAZY_BUILTINS[feature]
      path.nil? || !held_by?(path, Thread.current)
    end

    # @frozen
    #: (Integer) -> bool
    def self.load_lazy_builtin idx
      return false if LOADED_BUILTINS[idx]
      owner = claim(idx)
      while owner != true
        return false if owner.equal?(Thread.current)
        wait_for idx, owner
        return false if LOADED_BUILTINS[idx]
        owner = claim(idx)
      end

      if LOADED_BUILTINS[idx]
        abandon(idx)
        return false
      end

      begin
        Primitive.rb_load_lazy_builtin(idx)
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

    # `DATA` for a main script with an `__END__`, which starts at `offset`. `unread` is what
    # was already read past it from an IO that can't seek.
    # @frozen
    #: (Integer, String, Integer, String, Integer) -> nil
    def self.define_data fd, path, offset, unread, lineno
      io = fd == 0 ? STDIN : File.new(fd, path: path)
      io.seek offset if offset > 0
      io.ungetbyte unread
      io.lineno = lineno
      Object.const_set :DATA, io
      nil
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

    #: () -> nil
    def self.autoload_did_you_mean
      Object.autoload(:DidYouMean, "did_you_mean")
      nil
    end

    # Loads did_you_mean for the first error displayed. Returns whether that gave
    # `exc` a `detailed_message` in place of `Exception`'s.
    #: (Exception) -> bool
    def self.load_did_you_mean exc
      return false unless Object.autoload?(:DidYouMean)
      find = ::Kernel.instance_method(:method)
      plain = find.bind_call(exc, :detailed_message).owner.equal?(Exception)
      begin
        Object.const_get(:DidYouMean)
      rescue Exception
        return false
      end
      plain && !find.bind_call(exc, :detailed_message).owner.equal?(Exception)
    end

    #: () -> bool
    def self.load_rubygems
      return false unless @lazy_gems
      @lazy_gems = false
      # Like boot, loading RubyGems is too slow to stress.
      Primitive.rb_gc_pause_stress(true)
      begin
        ::Kernel.require("rubygems")
      ensure
        Primitive.rb_gc_pause_stress(false)
      end
    end
  end
end

module RubyVM::FeatureLoader
  # `$LOAD_PATH`'s own methods.
  module LoadPath
    # What `require feature` would load, as [:rb or :so, path], without loading
    # it; nil when nothing would. A feature built into the interpreter has an
    # "<internal:...>" path.
    # @frozen
    #: (untyped) -> [Symbol, String]?
    def resolve_feature_path feature
      feature = File.path(feature)
      path = RubyVM::FeatureLoader.find_feature_or_file(feature)
      if path.nil?
        builtin = RubyVM::FeatureLoader::LAZY_BUILTINS.key?(feature) || RubyVM::FeatureLoader::PROVIDED.include?(feature)
        return builtin ? [:rb, "<internal:#{feature.delete_suffix(".rb")}>"] : nil
      end
      [path.end_with?(".rb") ? :rb : :so, path]
    end
  end
end
$LOAD_PATH.extend(RubyVM::FeatureLoader::LoadPath)

module Kernel
  #: (untyped) -> bool
  def require feature
    feature = File.path(feature)
    return Primitive.send(Ractor, :__on_main, :require, feature.dup) unless Ractor.main?
    # Core defines everything in the stdlib's monitor.rb, which Ruby preloads.
    return false if feature == "monitor" || feature == "monitor.rb"
    return false if RubyVM::FeatureLoader.provided?(feature)
    path = RubyVM::FeatureLoader.find_feature_or_file(feature)
    if path.nil?
      idx = RubyVM::FeatureLoader::LAZY_BUILTINS[feature]
      return RubyVM::FeatureLoader.load_lazy_builtin(idx) unless idx.nil?
      return false if RubyVM::FeatureLoader::PROVIDED.include?(feature) || $LOADED_FEATURES.include?(feature)
      if RubyVM::FeatureLoader.load_rubygems
        return ::Kernel.instance_method(:require).bind_call(self, feature)
      end
      raise Primitive.rb_new_load_error("cannot load such file -- #{feature}", feature)
    end

    # Repeated in `require_relative`: a shared method would show up in backtraces.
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
    feature = File.path(feature)
    # Never calls `require`: `self` can define its own, as Bundler does, and
    # RubyGems replaces Kernel's.
    expanded = Primitive.rb_expand_relative(feature)
    path = RubyVM::FeatureLoader.find_feature_or_file(expanded)
    ::Kernel.raise Primitive.rb_new_load_error("cannot load such file -- #{expanded}", expanded) if path.nil?
    return Primitive.send(Ractor, :__on_main, :require_relative, path) unless Ractor.main?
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
  Primitive.rb_autoload(self, :EmbeddedFiles, "zruby/embedded_files")
  Primitive.rb_autoload(self, :Profiler, Primitive.rb_lazy_builtin_index(:"zruby/profiler"))
  Primitive.rb_autoload(self, :JSON, Primitive.rb_lazy_builtin_index(:"zruby/json"))
  Primitive.rb_autoload(self, :Zlib, Primitive.rb_lazy_builtin_index(:"zruby/zlib"))
  Primitive.rb_autoload(self, :OpenSSL, Primitive.rb_lazy_builtin_index(:"zruby/openssl"))
  Primitive.rb_autoload(self, :Prism, Primitive.rb_lazy_builtin_index(:"zruby/prism"))
  Primitive.rb_autoload(self, :IOConsole, Primitive.rb_lazy_builtin_index(:"zruby/io_console"))
  Primitive.rb_autoload(self, :Etc, Primitive.rb_lazy_builtin_index(:"zruby/etc"))
  Primitive.rb_autoload(self, :MkMf, Primitive.rb_lazy_builtin_index(:"zruby/mkmf"))
  Primitive.rb_autoload(self, :PTY, Primitive.rb_lazy_builtin_index(:"zruby/pty"))
  Primitive.rb_autoload(self, :Syslog, Primitive.rb_lazy_builtin_index(:"zruby/syslog"))
  Primitive.rb_autoload(self, :Types, Primitive.rb_lazy_builtin_index(:"zruby/types"))
end
