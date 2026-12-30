# frozen_string_literal: true

class EOFError < IOError
end

class IO
  include Enumerable

  READABLE = 1
  PRIORITY = 2
  WRITABLE = 4
  SEEK_SET = 0
  SEEK_CUR = 1
  SEEK_END = 2

  module WaitReadable
  end

  module WaitWritable
  end

  class EAGAINWaitReadable < Errno::EAGAIN
    include WaitReadable
  end

  class EAGAINWaitWritable < Errno::EAGAIN
    include WaitWritable
  end

  class EINPROGRESSWaitWritable < Errno::EINPROGRESS
    include WaitWritable
  end

  class TimeoutError < IOError
  end

  # @frozen
  #: (Integer, ?(String | Integer | nil), **untyped) -> self
  def initialize fd, mode = (mode_omitted = true; nil), **opts
    warn "warning: IO::new() does not take block; use IO::open() instead" if block_given?
    fd = Primitive.coerce_to(fd, :long)
    mode = IO.__send__(:__coerce_fd_mode, mode, mode_omitted, opts)
    autoclose = opts.fetch(:autoclose, true)
    Primitive.rb_builtin_io_for_fd(self, fd, mode, autoclose, -1)
    begin
      Primitive.rb_builtin_io_apply_open_opts(self, mode, opts)
      path_opt = opts[:path]
      Primitive.rb_setiv(self, :path, Primitive.coerce_to(path_opt, :str).dup.freeze) unless path_opt.nil?
    rescue Exception
      Primitive.rb_builtin_io_set_autoclose(self, false)
      raise
    end
    self
  end

  # @frozen
  #: () -> self
  def to_io
    self
  end

  # @frozen
  #: (?Array[untyped]?, ?Array[untyped]?, ?Array[untyped]?, ?(Integer | Float | nil)) -> [Array[IO], Array[IO], Array[IO]]?
  def self.select reads, writes = nil, excepts = nil, timeout = nil
    scheduler = Fiber.current_scheduler
    if !scheduler.nil? && Primitive.rb_respond_to(scheduler, :io_select)
      return scheduler.io_select(reads, writes, excepts, timeout)
    end
    Primitive.rb_builtin_io_select(reads, writes, excepts, timeout)
  end

  # @frozen
  #: (?(Integer | Float | nil)) -> (IO | bool | nil)
  def wait_readable timeout = nil
    unless Fiber.current_scheduler.nil?
      return true if __read_pending?
      return __scheduled_wait(READABLE, timeout) ? self : nil
    end
    Primitive.rb_builtin_io_wait(self, false, timeout)
  end

  # @frozen
  #: (?(Integer | Float | nil)) -> IO?
  def wait_writable timeout = nil
    return __scheduled_wait(WRITABLE, timeout) ? self : nil unless Fiber.current_scheduler.nil?
    Primitive.rb_builtin_io_wait(self, true, timeout)
  end

  # @frozen
  #: (?(Integer | Float | nil)) -> (IO | bool | nil)
  def wait_priority timeout = nil
    return true if __read_pending?
    return __scheduled_wait(PRIORITY, timeout) ? self : nil unless Fiber.current_scheduler.nil?
    ready = IO.select(nil, nil, [self], timeout)
    return nil if ready.nil?
    ready[2].empty? ? false : self
  end

  WAIT_MODES = {
    r: READABLE, read: READABLE, readable: READABLE,
    w: WRITABLE, write: WRITABLE, writable: WRITABLE,
    rw: READABLE | WRITABLE, read_write: READABLE | WRITABLE, readable_writable: READABLE | WRITABLE,
  }.freeze
  private_constant :WAIT_MODES

  SHELL_KEYWORDS = %w[
    ! . : break case continue do done elif else esac eval exec exit export
    fi for if in readonly return set shift then times trap until unset while
  ].freeze
  private_constant :SHELL_KEYWORDS

  # What to run for `prog` and `args`: a name for errors, the program's path or nil if there
  # isn't one, and its arguments. `path` is where to look, rather than `ENV["PATH"]`.
  #: (untyped, Array, ?String?) -> [String, String?, Array[String]]
  def self.__exec_command prog, args, path = nil
    if Primitive.rb_builtin_is_array(prog) || Primitive.rb_respond_to(prog, :to_ary)
      pair = Primitive.coerce_to(prog, :array)
      raise ArgumentError, "wrong first argument" unless pair.size == 2
      name = __exec_string(pair[0])
      argv = [__exec_string(pair[1])]
    else
      name = __exec_string(prog)
      argv = [name]
      if args.empty?
        return [name, "/bin/sh", ["sh", "-c", name]] if name.b.match?(/[*?{}\[\]<>()~&|\\$;'`"\n#]/n)
        argv = name.b.split(/[ \t]+/n)
        argv.shift if argv[0] == ""
        first = argv[0] || ""
        return [name, "/bin/sh", ["sh", "-c", name]] if first.include?("=".b) || SHELL_KEYWORDS.include?(first)
        name = first
      end
    end
    args.each { |arg| argv << __exec_string(arg) }
    [name, __find_program(name, path || ENV["PATH"] || "/usr/local/bin:/usr/bin:/bin:."), argv]
  end

  #: (untyped) -> String
  def self.__exec_string obj
    str = Primitive.coerce_to(obj, :str)
    raise ArgumentError, "string contains null byte" if str.b.include?("\0")
    str
  end

  #: (String, String) -> String?
  def self.__find_program name, path
    return name if name.include?("/")
    return nil if name.empty?
    path.split(":", -1).each do |dir|
      file = "#{dir.empty? ? "." : dir}/#{name}"
      return file if File.file?(file) && File.executable?(file)
    end
    nil
  end

  # The names and values in `env`, one after the other.
  #: (Hash) -> Array[String?]
  def self.__exec_env env
    pairs = []
    env.each do |k, v|
      k = Primitive.coerce_to(k, :str)
      raise ArgumentError, "environment name contains a equal : #{k}" if k.include?("=")
      pairs << __exec_string(k) << (v.nil? ? nil : __exec_string(v))
    end
    pairs
  end

  #: (untyped) -> bool
  def self.__exec_option? key
    case key
    when Symbol
      EXEC_OPTIONS.include?(key) || !__exec_limit(key).nil?
    when Integer, IO, Array then true
    else false
    end
  end

  # The resource an option such as `:rlimit_core` limits.
  #: (Symbol) -> Integer?
  def self.__exec_limit key
    name = key.name
    Primitive.rb_process_rlimit_resource(name.delete_prefix("rlimit_").upcase) if name.start_with?("rlimit_") && name == name.downcase
  end

  # Turns the options of `spawn` into what `rb_builtin_io_popen` takes, and yields that. `piped`
  # has the child's descriptors that are to be a pipe. `tty` is a descriptor of ours to make the
  # child's controlling terminal and stdio. The files it opens are closed afterwards.
  #: (Hash, ?Array[Integer], ?Integer?) { (Array) -> untyped } -> untyped
  def self.__exec_options opts, piped = [], tty = nil
    chdir = unsetenv = close_others = pgroup = umask = nil
    limits = []
    # From the child's descriptors to ours, `:close`, `[:child, fd]` or `[:open, path, mode, perm]`.
    fds = {}
    opts.each do |key, val|
      case key
      when :in, :out, :err, Integer, IO, Array
        source = __exec_redirect(key, val)
        (key.is_a?(Array) ? key : [key]).each do |k|
          fd = __exec_fd(k)
          raise ArgumentError, "fd #{fd} specified twice" if fds.key?(fd)
          fds[fd] = source
        end
      when :chdir then chdir = File.path(val)
      when :unsetenv_others then unsetenv = __exec_flag(key, val)
      when :close_others then close_others = __exec_flag(key, val)
      when :umask then umask = __exec_int(val) & 0o7777
      when :pgroup
        if val
          pgroup = val == true ? 0 : __exec_int(val)
          raise ArgumentError, "negative process group ID : #{pgroup}" if pgroup < 0
        end
      when :exception then raise ArgumentError, "exception option is not allowed"
      when Symbol
        resource = __exec_limit(key)
        raise ArgumentError, "wrong exec option symbol: #{key}" if resource.nil?
        values = Array === val ? val : [val]
        raise ArgumentError, "wrong exec rlimit option" unless values.size.between?(1, 2)
        limits << resource << __exec_limit_value(values[0]) << __exec_limit_value(values[-1])
      else raise ArgumentError, "wrong exec option: #{key.class}"
      end
    end
    piped.each do |fd|
      raise ArgumentError, "fd #{fd} specified twice" if fds.key?(fd)
      fds[fd] = -1
    end

    # A child's descriptor is what it was itself redirected to.
    children = fds.select { |_, source| source.is_a?(Array) && source[0] == :child }
    children.each do |fd, source|
      depth = 0
      while source.is_a?(Array) && source[0] == :child
        raise ArgumentError, "cyclic child fd redirection from #{children[fd][1]}" if depth > children.size
        depth += 1
        source = fds[source[1]]
      end
      raise ArgumentError, "child fd #{children[fd][1]} is not redirected" if source.nil? || source == :close
      children[fd] = [source]
    end
    children.each { |fd, source| fds[fd] = source[0] }

    # Opened once for each option, so that `[:out, :err] => path` shares an offset.
    opened = {}.compare_by_identity
    begin
      redirects = []
      closes = []
      fds.each do |fd, source|
        if source == :close
          closes << fd
        else
          source = (opened[source] ||= __exec_open(source)).fileno if source.is_a?(Array)
          redirects << fd << source
        end
      end
      yield [chdir, unsetenv, close_others, pgroup, umask, limits, redirects, closes, tty]
    ensure
      opened.each_value(&:close)
    end
  end

  #: (Array) -> File
  def self.__exec_open source
    File.open(source[1], source[2], source[3])
  rescue SystemCallError => e
    raise SystemCallError.new(source[1], e.errno)
  end

  #: (untyped) -> Integer
  def self.__exec_int val
    val = val.to_i if Float === val
    val = Primitive.coerce_to(val, :long)
    raise RangeError, "integer #{val} too #{val < 0 ? "small" : "big"} to convert to 'int'" unless val.between?(-(2**31), 2**31 - 1)
    val
  end

  #: (Symbol, untyped) -> bool?
  def self.__exec_flag key, val
    raise ArgumentError, "expected true or false as #{key}: #{val.inspect}" unless val.nil? || val == true || val == false
    val
  end

  #: (untyped) -> Integer
  def self.__exec_limit_value val
    val = Primitive.coerce_to(val, :long) unless Integer === val
    Process.__send__(:rlimit_value, val)
  end

  # What a redirect option gives the child, as `__exec_options` keeps it.
  #: (untyped, untyped) -> (Integer | Symbol | Array)
  def self.__exec_redirect key, val
    case val
    when :close then return :close
    when Symbol
      raise ArgumentError, "wrong exec redirect symbol: #{val}" unless STDIO_FDS.key?(val)
      return STDIO_FDS[val]
    when Integer, IO then return __exec_fd(val)
    when Array
      return [:child, __exec_fd(val[1])] if val.size == 2 && val[0] == :child
      return [:open, File.path(val[0]), val[1].nil? ? "r" : val[1], val[2].nil? ? 0o644 : val[2]]
    when String
      # Opened for writing only if every target is an output.
      write = (key.is_a?(Array) ? key : [key]).all? { |k| __exec_fd(k).between?(1, 2) }
      return [:open, File.path(val), write ? "w" : "r", 0o644]
    end
    io = IO.try_convert(val)
    return __exec_fd(io) if io
    if Primitive.rb_respond_to(val, :to_path) || Primitive.rb_respond_to(val, :to_str)
      return __exec_redirect(key, File.path(val))
    end
    raise ArgumentError, "wrong exec redirect action"
  end

  #: (untyped) -> Integer
  def self.__exec_fd obj
    fd = STDIO_FDS[obj] if obj.is_a?(Symbol)
    fd ||= obj.is_a?(Integer) ? __exec_int(obj) : IO.try_convert(obj)&.fileno
    raise ArgumentError, "wrong exec redirect" if fd.nil?
    raise ArgumentError, "negative file descriptor" if fd < 0
    fd
  end

  # Runs a program with `rb_builtin_io_popen` and returns what that does, or raises if it
  # didn't start. `names` are what to call the steps that can fail.
  #: (untyped, String?, Array, Array?, untyped, Array, Hash) -> untyped
  def self.__exec_start klass, program, argv, env, mode, options, names
    $stdout.flush
    $stderr.flush
    result = Primitive.rb_builtin_io_popen(klass, program, argv, env, mode, options)
    return result unless Primitive.rb_builtin_is_array(result)
    pid, errno, step = result
    $? = Process::Status.new(pid, 127 << 8) if pid
    raise SystemCallError.new(names[step.to_sym] || step, errno)
  end

  STDIO_FDS = { in: 0, out: 1, err: 2 }.freeze
  EXEC_OPTIONS = %i[in out err chdir unsetenv_others close_others umask pgroup].freeze
  private_constant :STDIO_FDS, :EXEC_OPTIONS
  private_class_method :__exec_command, :__exec_string, :__find_program, :__exec_env, :__exec_option?, :__exec_limit,
    :__exec_options, :__exec_open, :__exec_int, :__exec_flag, :__exec_limit_value, :__exec_redirect, :__exec_fd, :__exec_start

  # `wait(events, timeout)` returns the ready events. The older forms, with mode
  # symbols or only a timeout, return the IO.
  # @frozen
  #: (*untyped) -> (IO | Integer | bool | nil)
  def wait *args
    if args.size == 2 && !args[0].is_a?(Symbol) && !args[1].is_a?(Symbol)
      events = Primitive.coerce_to(args[0], :int)
      raise ArgumentError, "Events must be positive integer!" if events <= 0
      timeout = args[1]
      return_io = false
    else
      events = 0
      timeout = nil
      timed = false
      args.each do |arg|
        if arg.is_a?(Symbol)
          events |= WAIT_MODES.fetch(arg) { raise ArgumentError, "unsupported mode: #{arg}" }
        elsif timed
          raise ArgumentError, "timeout given more than once"
        else
          timeout = arg
          timed = true
        end
      end
      events = READABLE if events == 0
      return_io = true
    end
    return(return_io ? true : READABLE) if events & READABLE != 0 && __read_pending?
    unless Fiber.current_scheduler.nil?
      ready = __scheduled_wait(events, timeout)
      return nil unless ready
      return(return_io ? self : ready)
    end
    ready = IO.select(
      events & READABLE == 0 ? nil : [self],
      events & WRITABLE == 0 ? nil : [self],
      events & PRIORITY == 0 ? nil : [self],
      timeout,
    )
    return nil if ready.nil?
    mask = (ready[0].empty? ? 0 : READABLE) | (ready[1].empty? ? 0 : WRITABLE) | (ready[2].empty? ? 0 : PRIORITY)
    return false if mask & events == 0
    return_io ? self : mask
  end

  # Runs the block, which calls a hook of the fiber scheduler that waits for this IO.
  # Closing the IO meanwhile raises an IOError in the fiber.
  # @frozen
  #: (untyped) { () -> untyped } -> untyped
  def __scheduled scheduler
    waiting = Primitive.rb_getiv(self, :__scheduled__)
    if waiting.nil?
      waiting = {}.compare_by_identity
      Primitive.rb_setiv(self, :__scheduled__, waiting)
    end
    target = Fiber.__send__(:const_get, :InterruptTarget).new(Fiber.current)
    waiting[target] = scheduler
    begin
      yield
    ensure
      waiting.delete(target)
      Primitive.send(target, :invalidate)
    end
  end

  # @frozen
  #: (Hash) -> void
  def __interrupt_scheduled waiting
    error = IOError.new("stream closed in another thread")
    until waiting.empty?
      target, scheduler = waiting.shift
      Primitive.send(target, :interrupt, error)
      Thread.handle_interrupt(Exception => :never) { scheduler.fiber_interrupt(target, error) }
    end
  end

  # Has the current fiber scheduler wait for `events`. What it returns: the events that
  # came, or something false after `timeout`.
  # @frozen
  #: (Integer, untyped) -> untyped
  def __scheduled_wait events, timeout
    scheduler = Fiber.current_scheduler
    raise IOError, "closed stream" if closed?
    ready = __scheduled(scheduler) { scheduler.io_wait(self, events, timeout) }
    raise IOError, "stream closed in another thread" if closed?
    ready
  end

  # Reads through the current fiber scheduler: a String, empty at the end of the file, or
  # a negative errno, or nil when the scheduler leaves reading to us.
  # @frozen
  #: (Integer, Integer?) -> (String | Integer | nil)
  def __scheduled_read length, from
    scheduler = Fiber.current_scheduler
    return nil unless Primitive.rb_respond_to(scheduler, from.nil? ? :io_read : :io_pread)
    Primitive.send(IO::Buffer, :with_memory, length) do |buffer|
      count = __scheduled(scheduler) do
        from.nil? ? scheduler.io_read(self, buffer, 0, length) : scheduler.io_pread(self, buffer, from, 0, length)
      end
      count = Primitive.coerce_to(count, :long)
      count < 0 ? count : buffer.get_string(0, count)
    end
  end

  # Writes through the current fiber scheduler: how many bytes, or a negative errno, or nil
  # when the scheduler leaves writing to us.
  # @frozen
  #: (String, Integer?) -> Integer?
  def __scheduled_write string, from
    scheduler = Fiber.current_scheduler
    return nil unless Primitive.rb_respond_to(scheduler, from.nil? ? :io_write : :io_pwrite)
    Primitive.send(IO::Buffer, :with_string, string) do |buffer|
      count = __scheduled(scheduler) do
        length = string.bytesize
        from.nil? ? scheduler.io_write(self, buffer, 0, length) : scheduler.io_pwrite(self, buffer, from, 0, length)
      end
      Primitive.coerce_to(count, :long)
    end
  end

  # Waits for whoever is writing out what `sync = false` held back, while the current
  # fiber scheduler runs other fibers.
  # @frozen
  #: () -> void
  def __scheduled_flush_wait
    waiting = Primitive.rb_getiv(self, :__flushing__)
    if waiting.nil?
      waiting = {}.compare_by_identity
      Primitive.rb_setiv(self, :__flushing__, waiting)
    end
    Primitive.send(Fiber, :block_on, Fiber.current_scheduler, self, waiting, nil) { !Primitive.rb_builtin_io_flushing_p(self) }
  end

  # @frozen
  #: () -> void
  def __scheduled_flush_done
    Primitive.send(Fiber, :unblock, self, Primitive.rb_getiv(self, :__flushing__), nil)
  end

  # The wait primitive returns true, rather than the IO, only for buffered input.
  # @frozen
  #: () -> bool
  def __read_pending?
    true.equal?(Primitive.rb_builtin_io_wait(self, false, 0))
  end
  private :__read_pending?

  #: (untyped, untyped, Integer?, Integer?) -> Integer
  def self.__copy_stream_ruby src, dst, copy_length, src_offset
    raise ArgumentError, "negative length #{copy_length} given" if copy_length && copy_length < 0
    if src_offset
      raise ArgumentError, "negative offset #{src_offset} given" if src_offset < 0
      raise TypeError, "cannot specify src_offset for non-IO" unless src.is_a?(IO)
      saved_pos = src.pos
      src.seek(src_offset, IO::SEEK_SET)
    end
    total = 0
    buf = +""
    use_readpartial = Primitive.rb_respond_to(src, :readpartial)
    begin
      while copy_length.nil? || total < copy_length
        want = copy_length ? copy_length - total : 65536
        want = 65536 if want > 65536
        chunk = if use_readpartial
          begin
            src.readpartial(want, buf)
          rescue EOFError
            nil
          end
        else
          src.read(want, buf)
        end
        break if chunk.nil? || chunk.empty?
        wrote = dst.write(chunk)
        total += wrote.to_i
      end
    ensure
      src.seek(saved_pos, IO::SEEK_SET) if saved_pos
    end
    total
  end
  private_class_method :__copy_stream_ruby

  # @frozen
  #: (IO | String, IO | String, ?Integer?, ?Integer?) -> Integer
  def self.copy_stream src, dst, copy_length = nil, src_offset = nil
    copy_length = Primitive.coerce_to(copy_length, :long) unless copy_length.nil?
    src_offset = Primitive.coerce_to(src_offset, :long) unless src_offset.nil?

    # As in CRuby, only an IO, a String or something with to_path is opened or
    # converted with to_io; anything else is read or written as it is.
    src_is_custom = !(IO === src || Primitive.rb_builtin_is_string(src) || Primitive.rb_respond_to(src, :to_path))
    dst_is_custom = !(IO === dst || Primitive.rb_builtin_is_string(dst) || Primitive.rb_respond_to(dst, :to_path))
    src_conv = src_is_custom ? nil : IO.try_convert(src)
    dst_conv = dst_is_custom ? nil : IO.try_convert(dst)

    src_io = src_conv
    dst_io = dst_conv
    begin
      src_io ||= src_is_custom ? src : File.open(src, "rb")
      dst_io ||= dst_is_custom ? dst : File.open(dst, "wb")
      if src_is_custom || dst_is_custom
        __copy_stream_ruby(src_io, dst_io, copy_length, src_offset)
      else
        Primitive.rb_builtin_io_copy_stream(self, src_io, dst_io, copy_length, src_offset)
      end
    ensure
      src_io.close if src_conv.nil? && !src_is_custom && src_io && !src_io.closed?
      dst_io.close if dst_conv.nil? && !dst_is_custom && dst_io && !dst_io.closed?
    end
  end

  # @frozen
  #: (untyped) -> IO?
  def self.try_convert obj
    return obj if IO === obj
    return nil unless Primitive.rb_respond_to(obj, :to_io)
    res = obj.to_io
    unless res.nil? || IO === res
      raise TypeError, "can't convert #{obj.class} into IO (#{obj.class}#to_io gives #{res.class})"
    end
    res
  end

  # @frozen
  #: (String, ?Integer?, ?Integer?, **untyped) -> String?
  def self.read name, length = nil, offset = nil, **opts
    name = File.path(name) unless Primitive.rb_builtin_is_string(name)
    open_args = opts[:open_args]
    cb = ->(io) do
      unless io.binmode?
        # IO.read still respects offset when given
      end
      if offset
        off = Primitive.coerce_to(offset, :long)
        raise ArgumentError, "negative offset #{off} given" if off < 0
        io.seek(off)
      end
      io.read(length)
    end
    if open_args
      open_args = Primitive.coerce_to(open_args, :array)
      open_opts = open_args.last.is_a?(Hash) ? open_args.last : nil
      pos_args = open_opts ? open_args[0..-2] : open_args
      if open_opts
        File.open(name, *pos_args, **open_opts, &cb)
      else
        File.open(name, *pos_args, &cb)
      end
    elsif opts.key?(:mode)
      open_opts = opts.dup
      open_opts.delete(:chomp)
      mode = open_opts.delete(:mode)
      File.open(name, mode, **open_opts, &cb)
    else
      open_opts = opts.dup
      open_opts.delete(:chomp)
      File.open(name, "r", **open_opts, &cb)
    end
  end

  # @frozen
  #: (String, ?Integer?, ?Integer?) -> String?
  def self.binread name, length = nil, offset = nil
    name = File.path(name) unless Primitive.rb_builtin_is_string(name)
    io = File.open(name, "rb")
    begin
      io.seek(offset) if offset
      io.read(length)
    ensure
      io.close
    end
  end

  # @frozen
  #: (untyped, ?(String | Integer | nil), ?(Integer | nil)) -> Integer
  def self.sysopen path, mode = "r", perm = 0o666
    path = File.path(path)
    mode = "r" if mode.nil?
    perm = 0o666 if perm.nil?
    mode = Primitive.coerce_to(mode, :str) unless Primitive.rb_builtin_is_fixnum(mode)
    perm = Primitive.coerce_to(perm, :long)
    Primitive.rb_builtin_file_open(path, mode, 0, perm, true)
  end

  # @frozen
  #: (Integer, ?(String | Integer | nil), **untyped) -> IO
  #: (Integer, ?(String | Integer | nil), **untyped) { (IO) -> untyped } -> untyped
  def self.open fd, mode = nil, **opts
    io = new(fd, mode, **opts)
    return io unless block_given?
    begin
      yield io
    ensure
      begin
        io.close unless io.closed?
      rescue IOError => e
        raise unless e.message == "closed stream"
      end
    end
  end

  #: (untyped, untyped, Hash) -> (Integer | String | nil)
  def self.__coerce_fd_mode mode, mode_omitted, opts
    raise ArgumentError, "mode specified twice" if !mode_omitted && !mode.nil? && !opts[:mode].nil?
    mode = opts[:mode] if (mode_omitted || mode.nil?) && !opts[:mode].nil?
    return nil if mode.nil?
    return mode if Primitive.rb_builtin_is_fixnum(mode)
    return Primitive.coerce_to(mode, :long) if Primitive.rb_respond_to(mode, :to_int)
    Primitive.coerce_to(mode, :str)
  end
  private_class_method :__coerce_fd_mode

  # @frozen
  #: (Integer, ?(String | Integer | nil), **untyped) -> IO
  def self.for_fd fd, mode = (mode_omitted = true; nil), **opts
    fd = Primitive.coerce_to(fd, :long)
    mode = __coerce_fd_mode(mode, mode_omitted, opts)
    autoclose = opts.fetch(:autoclose, true)
    io = Primitive.rb_builtin_io_for_fd(self, fd, mode, autoclose, -1)
    begin
      Primitive.rb_builtin_io_apply_open_opts(io, mode, opts)
    rescue Exception
      Primitive.rb_builtin_io_set_autoclose(io, false)
      raise
    end
  end

  # @frozen
  #: () -> Encoding?
  def external_encoding
    Primitive.rb_builtin_io_external_encoding(self)
  end

  # @frozen
  #: () -> Encoding?
  def internal_encoding
    Primitive.rb_builtin_io_internal_encoding(self)
  end

  # @frozen
  #: (*untyped, **untyped) -> self
  def set_encoding *args, **opts
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..2)" if args.empty? || args.size > 2
    Primitive.rb_builtin_io_set_encoding(self, args[0], args.size == 2, args[1], opts.empty? ? nil : opts)
  end

  # @frozen
  #: () -> Encoding?
  def set_encoding_by_bom
    Primitive.rb_builtin_io_set_encoding_by_bom(self)
  end

  # @frozen
  #: () -> self
  def binmode
    Primitive.rb_builtin_io_binmode(self)
  end

  # @frozen
  #: () -> bool
  def binmode?
    Primitive.rb_builtin_io_binmode_p(self)
  end

  # @frozen
  #: (*untyped, **untyped) ?{ (IO?) -> untyped } -> (IO | untyped)
  def self.popen *args, **opts
    raise ArgumentError, "wrong number of arguments (given 0, expected 1..3)" if args.empty?

    env = nil
    if args.size >= 2 && (args[0].is_a?(Hash) || Primitive.rb_respond_to(args[0], :to_hash))
      h = args.shift
      env = h.is_a?(Hash) ? h : h.to_hash
    end

    cmd = args.shift
    mode = "r"
    unless args.empty?
      if args.size == 1 && (args[0].is_a?(Hash) || Primitive.rb_respond_to(args[0], :to_hash))
        h = args.shift
        opts = (h.is_a?(Hash) ? h : h.to_hash).merge(opts)
      else
        mode = args.shift
        mode = "r" if mode.nil?
        mode = Primitive.coerce_to(mode, :str) unless Primitive.rb_builtin_is_fixnum(mode)
        unless args.empty?
          h = args.shift
          raise ArgumentError, "wrong number of arguments" unless args.empty?
          raise TypeError, "no implicit conversion of #{h.class} into Hash" unless h.is_a?(Hash) || Primitive.rb_respond_to(h, :to_hash)
          opts = (h.is_a?(Hash) ? h : h.to_hash).merge(opts)
        end
      end
    end

    cmd_args = []
    if Primitive.rb_builtin_is_array(cmd) || Primitive.rb_respond_to(cmd, :to_ary)
      cmd_args = Primitive.coerce_to(cmd, :array).dup
      raise ArgumentError, "empty command" if cmd_args.empty?
      if cmd_args.size >= 2 && (cmd_args[0].is_a?(Hash) || Primitive.rb_respond_to(cmd_args[0], :to_hash))
        h = cmd_args.shift
        inner_env = h.is_a?(Hash) ? h : h.to_hash
        env = env ? env.merge(inner_env) : inner_env
        # Only looked at in here, not in an env that comes before the command.
        path = inner_env["PATH"]
      end
      if cmd_args.size >= 2 && (cmd_args[-1].is_a?(Hash) || Primitive.rb_respond_to(cmd_args[-1], :to_hash))
        h = cmd_args.pop
        opts = (h.is_a?(Hash) ? h : h.to_hash).merge(opts)
      end
      cmd = cmd_args.shift
      # Never a command line, even without arguments.
      cmd = [cmd, cmd] if cmd_args.empty? && !(Primitive.rb_builtin_is_array(cmd) || Primitive.rb_respond_to(cmd, :to_ary))
    else
      cmd = Primitive.coerce_to(cmd, :str)
    end

    # Which of the child's descriptors the IO is connected to.
    piped = if Primitive.rb_builtin_is_fixnum(mode)
      [[1], [0], [0, 1]][mode & 3]
    elsif mode.include?("+")
      [0, 1]
    else
      mode.start_with?("r") ? [1] : [0]
    end

    if cmd == "-"
      raise ArgumentError, "invalid access mode #{mode}" if piped.nil?
      if piped.size == 2
        ours, theirs = Primitive.rb_builtin_io_pipe(true).map { |fd| Primitive.rb_builtin_io_for_fd(IO, fd, "r+", true, -1) }
      elsif piped == [0]
        theirs, ours = IO.pipe
      else
        ours, theirs = IO.pipe
      end
      pid = Process.fork
      if pid.nil?
        ours.close
        $stdin.reopen(theirs) if piped.include?(0)
        $stdout.reopen(theirs) if piped.include?(1)
        $stdout.sync = true
        # Our pipes are nonblocking, which a program that the child may `exec` doesn't expect.
        Primitive.rb_builtin_io_set_nonblock(theirs, false)
        theirs.close
        return nil unless block_given?
        # The child ends with the block, whichever way the block ends: no `ensure` or
        # `at_exit` of the parent runs in it, and its status is always 0.
        begin
          yield(nil)
        ensure
          begin
            $stdout.flush
            $stderr.flush
          ensure
            Kernel.exit!(0)
          end
        end
      else
        theirs.close
        io = Primitive.rb_builtin_io_for_fd(self, ours, mode, true, pid)
        Primitive.rb_builtin_io_apply_open_opts(io, mode, opts)
        return io unless block_given?
        begin
          return yield(io)
        ensure
          io.close unless io.closed?
        end
      end
    end

    env_pairs = __exec_env(env) if env
    name, program, argv = __exec_command(cmd, cmd_args, path)
    exec_opts, opts = opts.partition { |k, _| __exec_option?(k) }.map(&:to_h)
    io = __exec_options(exec_opts, piped || []) do |options|
      __exec_start(self, program, argv, env_pairs, mode, options, { exec: name })
    end
    Primitive.rb_builtin_io_apply_open_opts(io, mode, opts)
    return io unless block_given?
    begin
      yield io
    ensure
      io.close unless io.closed?
    end
  end

  # @frozen
  #: (?(Encoding | String)?, ?(Encoding | String)?, **untyped) ?{ (IO, IO) -> untyped } -> (Array[IO] | untyped)
  def self.pipe ext_enc = nil, int_enc = nil, **opts
    r_mode = if !ext_enc.nil?
      ext_s = ext_enc.is_a?(Encoding) ? ext_enc.name : Primitive.coerce_to(ext_enc, :str)
      if !int_enc.nil?
        int_s = int_enc.is_a?(Encoding) ? int_enc.name : Primitive.coerce_to(int_enc, :str)
        "r:#{ext_s}:#{int_s}"
      else
        "r:#{ext_s}"
      end
    else
      "r"
    end
    r = allocate
    w = allocate
    fds = Primitive.rb_builtin_io_pipe(false)
    Primitive.send(r, :initialize, fds[0], r_mode, **opts)
    Primitive.send(w, :initialize, fds[1], "w")
    Primitive.rb_builtin_io_mark_pipe(r)
    Primitive.rb_builtin_io_mark_pipe(w)
    ios = [r, w]
    return ios unless block_given?
    begin
      yield r, w
    ensure
      r.close unless r.closed?
      w.close unless w.closed?
    end
  end

  # @frozen
  #: (*untyped) -> Integer
  def write *args
    return 0 if args.empty?
    total = 0
    i = 0
    while i < args.length
      s = args[i]
      unless Primitive.rb_builtin_is_string(s)
        res = s.to_s
        s = if Primitive.rb_builtin_is_string(res)
          res
        else
          cls = Primitive.rb_obj_class(s)
          "#<#{cls.name || cls.to_s}:0x#{::Kernel.sprintf('%016x', Primitive.address_of(s))}>"
        end
      end
      total += Primitive.rb_builtin_io_write(self, s)
      i += 1
    end
    total
  end

  # @frozen
  #: (?Integer?, ?String?) -> String?
  def read length = nil, outbuf = nil
    length = Primitive.coerce_to(length, :long) unless length.nil?
    outbuf = Primitive.coerce_to(outbuf, :str) unless outbuf.nil?
    Primitive.rb_builtin_io_read(self, length, outbuf)
  end

  # @frozen
  #: (?(String | Integer)?, ?Integer?, ?chomp: bool) -> String?
  def gets sep = $/, limit = nil, chomp: false
    sep, limit = io_parse_gets_args(sep, limit)
    io_gets_raw(sep, limit, chomp)
  end

  #: (untyped, untyped) -> Array
  private def io_parse_gets_args sep, limit
    if !sep.nil? && !Primitive.rb_builtin_is_string(sep) && limit.nil?
      if sep.is_a?(Integer)
        limit = sep
        sep = $/
      elsif Primitive.rb_respond_to(sep, :to_str)
        sep = String.try_convert(sep) || raise(TypeError, "no implicit conversion of #{sep.class} into String")
      elsif Primitive.rb_respond_to(sep, :to_int)
        limit = Primitive.coerce_to(sep, :long)
        sep = $/
      else
        raise TypeError, "no implicit conversion of #{sep.class} into String"
      end
    end
    limit = Primitive.coerce_to(limit, :long) if !limit.nil? && !limit.is_a?(Integer)
    if !sep.nil? && !Primitive.rb_builtin_is_string(sep)
      sep = String.try_convert(sep) || raise(TypeError, "no implicit conversion of #{sep.class} into String")
    end
    [sep, limit]
  end

  #: (String?, Integer?, untyped) -> String?
  private def io_gets_raw sep, limit, chomp
    line = Primitive.rb_builtin_io_gets(self, sep, limit)
    if chomp && line && !sep.nil?
      if sep == "\n"
        line = line.chomp
      elsif sep == ""
        line = line.chomp("") if line.end_with?("\n\n") || line.end_with?("\r\n\r\n")
      else
        line = line.chomp(sep)
      end
    end
    line
  end

  #: (untyped, untyped, untyped, Hash, bool) -> Integer
  def self.__write_file path, data, offset, opts, bin
    path = File.path(path) unless Primitive.rb_builtin_is_string(path)
    data = data.to_s unless Primitive.rb_builtin_is_string(data)
    open_args = opts[:open_args]
    if open_args
      open_args = Primitive.coerce_to(open_args, :array)
      open_opts = open_args.last.is_a?(Hash) ? open_args.last : nil
      pos_args = open_opts ? open_args[0..-2] : open_args
      cb = ->(f) do
        f.binmode if bin
        f.seek(Primitive.coerce_to(offset, :long)) if offset
        f.write(data)
      end
      if open_opts
        File.open(path, *pos_args, **open_opts, &cb)
      else
        File.open(path, *pos_args, &cb)
      end
    elsif opts.key?(:mode)
      open_opts = opts.dup
      mode = open_opts.delete(:mode)
      mode = "wb" if bin && mode == "w"
      File.open(path, mode, **open_opts) do |f|
        f.binmode if bin
        f.seek(Primitive.coerce_to(offset, :long)) if offset
        f.write(data)
      end
    elsif offset
      offset = Primitive.coerce_to(offset, :long)
      File.open(path, File::WRONLY | File::CREAT, **opts) do |f|
        f.binmode if bin
        f.seek(offset)
        f.write(data)
      end
    else
      File.open(path, bin ? "wb" : "w", **opts) do |f|
        f.write(data)
      end
    end
  end
  private_class_method :__write_file

  # @frozen
  #: (String, untyped, ?Integer?, **untyped) -> Integer
  def self.write path, data, offset = nil, **opts
    __write_file(path, data, offset, opts, false)
  end

  # @frozen
  #: (String, untyped, ?Integer?, **untyped) -> Integer
  def self.binwrite path, data, offset = nil, **opts
    __write_file(path, data, offset, opts, true)
  end

  # @frozen
  #: () -> Integer
  def lineno
    Primitive.rb_builtin_io_lineno(self)
  end

  # @frozen
  #: (Integer) -> Integer
  def lineno= val
    val = Primitive.coerce_to(val, :long)
    Primitive.rb_builtin_io_set_lineno(self, val)
  end

  # @frozen
  #: () -> Integer
  def rewind
    Primitive.rb_builtin_io_rewind(self)
  end

  # @frozen
  #: () -> String?
  def getc
    Primitive.rb_builtin_io_getc(self)
  end

  # @frozen
  #: () -> String
  def readchar
    c = getc
    raise EOFError, "end of file reached" if c.nil?
    c
  end

  # @frozen
  #: () { (String) -> void } -> self
  #: () -> Enumerator[String, self]
  def each_char
    return enum_for(:each_char) unless block_given?
    while c = getc
      yield c
    end
    self
  end

  # @frozen
  #: () { (Integer) -> void } -> self
  #: () -> Enumerator[Integer, self]
  def each_codepoint
    return enum_for(:each_codepoint) unless block_given?
    while c = getc
      yield c.ord
    end
    self
  end

  # @frozen
  #: (?(String | Integer)?, ?Integer?, **untyped) { (String) -> void } -> self
  #: (?(String | Integer)?, ?Integer?, **untyped) -> Enumerator[String, self]
  def each_line sep = $/, limit = nil, chomp: false, **opts
    return enum_for(:each_line, sep, limit, chomp: chomp) unless block_given?
    sep, limit = io_parse_gets_args(sep, limit)
    raise ArgumentError, "invalid limit: 0 for each_line" if limit == 0
    limit = nil if limit && limit < 0
    while line = io_gets_raw(sep, limit, chomp)
      yield line
    end
    self
  end
  alias each each_line

  # @frozen
  #: (?(String | Integer)?, ?Integer?, ?chomp: bool) -> String
  def readline sep = $/, limit = nil, chomp: false
    res = gets(sep, limit, chomp: chomp)
    raise EOFError, "end of file reached" if res.nil?
    res
  end

  # @frozen
  #: (?(String | Integer)?, ?Integer?, **untyped) -> Array[String]
  def readlines sep = $/, limit = nil, chomp: false, **opts
    sep, limit = io_parse_gets_args(sep, limit)
    raise ArgumentError, "invalid limit: 0 for readlines" if limit == 0
    limit = nil if limit && limit < 0
    lines = []
    while line = io_gets_raw(sep, limit, chomp)
      lines << line
    end
    lines
  end

  # @frozen
  #: (String, ?(String | Integer)?, ?Integer?, **untyped) { (String) -> void } -> nil
  #: (String, ?(String | Integer)?, ?Integer?, **untyped) -> Enumerator[String, nil]
  def self.foreach name, sep = $/, limit = nil, **opts, &block
    return enum_for(:foreach, name, sep, limit, **opts) unless block_given?
    path = File.path(name) unless Primitive.rb_builtin_is_string(name)
    path ||= name
    open_opts = opts.dup
    chomp = open_opts.delete(:chomp) || false
    mode = open_opts.delete(:mode) || "r"
    File.open(path, mode, **open_opts) do |f|
      f.each_line(sep, limit, chomp: chomp, &block)
    end
    nil
  end

  # @frozen
  #: (String, ?(String | Integer)?, ?Integer?, **untyped) -> Array[String]
  def self.readlines name, sep = $/, limit = nil, **opts
    path = File.path(name) unless Primitive.rb_builtin_is_string(name)
    path ||= name
    open_opts = opts.dup
    chomp = open_opts.delete(:chomp) || false
    mode = open_opts.delete(:mode) || "r"
    File.open(path, mode, **open_opts) do |f|
      f.readlines(sep, limit, chomp: chomp)
    end
  end

  # @frozen
  #: (Integer, Integer, ?String?) -> String
  def pread maxlen, offset, outbuf = nil
    maxlen = Primitive.coerce_to(maxlen, :long)
    offset = Primitive.coerce_to(offset, :long)
    outbuf = Primitive.coerce_to(outbuf, :str) unless outbuf.nil?
    Primitive.rb_builtin_io_pread(self, maxlen, offset, outbuf)
  end

  # @frozen
  #: (untyped, Integer) -> Integer
  def pwrite str, offset
    str = str.to_s unless Primitive.rb_builtin_is_string(str)
    offset = Primitive.coerce_to(offset, :long)
    Primitive.rb_builtin_io_pwrite(self, str, offset)
  end

  # @frozen
  #: (Integer, ?String?, ?exception: bool) -> (String | Symbol | nil)
  def read_nonblock maxlen, outbuf = nil, exception: true
    raise ArgumentError, "expected true or false as exception: #{exception.inspect}" unless exception == true || exception == false
    outbuf = Primitive.coerce_to(outbuf, :str) unless outbuf.nil?
    Primitive.rb_builtin_io_read_nonblock(self, maxlen, outbuf, exception, false, true)
  end

  # @frozen
  #: (Integer, ?String?) -> String
  def sysread maxlen, outbuf = nil
    outbuf = Primitive.coerce_to(outbuf, :str) unless outbuf.nil?
    Primitive.rb_builtin_io_read_nonblock(self, maxlen, outbuf, true, true, false)
  end

  # @frozen
  #: (Integer, ?String?) -> String
  def readpartial maxlen, outbuf = nil
    outbuf = Primitive.coerce_to(outbuf, :str) unless outbuf.nil?
    Primitive.rb_builtin_io_read_nonblock(self, maxlen, outbuf, true, true, true)
  end

  # @frozen
  #: (untyped, ?exception: bool) -> (Integer | Symbol)
  def write_nonblock str, exception: true
    raise ArgumentError, "expected true or false as exception: #{exception.inspect}" unless exception == true || exception == false
    str = str.to_s unless Primitive.rb_builtin_is_string(str)
    Primitive.rb_builtin_io_write_nonblock(self, str, exception, false)
  end

  # @frozen
  #: (untyped) -> Integer
  def syswrite str
    str = str.to_s unless Primitive.rb_builtin_is_string(str)
    Primitive.rb_builtin_io_write_nonblock(self, str, true, true)
  end

  # @frozen
  #: () -> bool
  def nonblock?
    Primitive.rb_builtin_io_nonblock_p(self)
  end

  # @frozen
  #: (boolish) -> boolish
  def nonblock= val
    Primitive.rb_builtin_io_set_nonblock(self, val)
  end

  # @frozen
  #: (?boolish) { (IO) -> untyped } -> untyped
  def nonblock mode = true
    prev = nonblock?
    self.nonblock = mode
    return prev unless block_given?

    begin
      yield self
    ensure
      self.nonblock = prev
    end
  end

  # @frozen
  #: () -> Numeric?
  def timeout
    Primitive.rb_getiv(self, :timeout)
  end

  # @frozen
  #: (Numeric?) -> Numeric?
  def timeout= duration
    Primitive.rb_builtin_io_set_timeout(self, duration)
    Primitive.rb_setiv(self, :timeout, duration)
  end

  # @frozen
  #: () -> bool
  def autoclose?
    Primitive.rb_builtin_io_autoclose_p(self)
  end

  # @frozen
  #: (boolish) -> boolish
  def autoclose= val
    Primitive.rb_builtin_io_set_autoclose(self, val)
  end

  # @frozen
  #: () -> bool
  def eof?
    Primitive.rb_builtin_io_eof_p(self)
  end
  alias_method :eof, :eof?

  # @frozen
  #: () -> Integer
  def pos
    Primitive.rb_builtin_io_pos(self)
  end
  alias tell pos

  # @frozen
  #: (Integer) -> Integer
  def pos= pos
    pos = Primitive.coerce_to(pos, :long)
    Primitive.rb_builtin_io_seek(self, pos, SEEK_SET)
    pos
  end

  # @frozen
  #: (Integer, ?(Integer | Symbol)) -> Integer
  def seek amount, whence = SEEK_SET
    amount = Primitive.coerce_to(amount, :long)
    Primitive.rb_builtin_io_seek(self, amount, whence)
  end

  # @frozen
  #: (Integer, ?(Integer | Symbol)) -> Integer
  def sysseek amount, whence = SEEK_SET
    amount = Primitive.coerce_to(amount, :long)
    Primitive.rb_builtin_io_sysseek(self, amount, whence)
  end

  # @frozen
  #: () -> Integer?
  def getbyte
    Primitive.rb_builtin_io_getbyte(self)
  end

  # @frozen
  #: () -> Integer
  def readbyte
    b = getbyte
    raise EOFError, "end of file reached" if b.nil?
    b
  end

  # @frozen
  #: () { (Integer) -> void } -> self
  #: () -> Enumerator[Integer, self]
  def each_byte
    return enum_for(:each_byte) unless block_given?
    while b = getbyte
      yield b
    end
    self
  end

  # @frozen
  #: (String | Integer | nil) -> nil
  def ungetbyte arg
    if arg.nil?
      Primitive.rb_builtin_io_ungetbyte(self, nil)
      return nil
    end
    bytes = if arg.is_a?(Integer)
      (arg & 0xFF).chr(Encoding::BINARY)
    else
      Primitive.coerce_to(arg, :str)
    end
    Primitive.rb_builtin_io_ungetbyte(self, bytes)
  end

  # @frozen
  #: (String | Integer) -> nil
  def ungetc arg
    raise TypeError, "no implicit conversion of nil into String" if arg.nil?
    ext = external_encoding || Encoding.default_external
    # Reads from a named external encoding are UTF-8, so that is what comes back.
    named = !ext.equal?(Encoding::UTF_8) && !ext.equal?(Encoding::BINARY)
    str = if arg.is_a?(Integer)
      arg.chr(named ? Encoding::UTF_8 : ext)
    else
      Primitive.coerce_to(arg, :str)
    end
    str = str.encode(ext) if named && str.encoding.equal?(Encoding::UTF_8)
    Primitive.rb_builtin_io_ungetbyte(self, str)
  end

  # @frozen
  #: () -> File::Stat
  def stat
    Primitive.send ::File::Stat, :from_raw, Primitive.rb_file_stat(self, true, true)
  end

  # @frozen
  #: () -> String
  def inspect
    path = Primitive.rb_getiv(self, :path)
    state = if closed?
      path ? "#{path} (closed)" : "(closed)"
    else
      path || "fd #{fileno}"
    end
    "#<#{self.class}:#{state}>"
  end

  # @frozen
  #: (Symbol, ?Integer, ?Integer) -> nil
  def advise advice, offset = 0, len = 0
    raise TypeError, "#{advice.inspect} is not a symbol" unless advice.is_a?(Symbol)
    offset = Primitive.coerce_to(offset, :long)
    len = Primitive.coerce_to(len, :long)
    unless advice == :normal || advice == :sequential || advice == :random ||
           advice == :dontneed || advice == :noreuse || advice == :willneed
      raise NotImplementedError, "Unsupported advice: #{advice.inspect}"
    end
    Primitive.rb_builtin_io_advise(self, advice, offset, len)
  end

  # @frozen
  #: (Integer, ?untyped) -> Integer
  def ioctl integer_cmd, arg = 0
    integer_cmd = Primitive.coerce_to(integer_cmd, :long)
    if !arg.nil? && arg != true && arg != false && !arg.is_a?(Integer) && !Primitive.rb_builtin_is_string(arg)
      if Primitive.rb_respond_to(arg, :to_str)
        arg = String.try_convert(arg)
      else
        arg = Primitive.coerce_to(arg, :long)
      end
    end
    Primitive.rb_builtin_io_ioctl(self, integer_cmd, arg)
  end

  # @frozen
  #: () -> bool
  def close_on_exec?
    Primitive.rb_builtin_io_close_on_exec_p(self)
  end

  # @frozen
  #: (boolish) -> boolish
  def close_on_exec= val
    Primitive.rb_builtin_io_set_close_on_exec(self, val)
  end

  # @frozen
  #: () -> String?
  def path
    Primitive.rb_getiv(self, :path)&.dup || Primitive.rb_builtin_io_stdio_name(self)
  end
  alias to_path path

  # @frozen
  #: () -> Integer
  def fsync
    Primitive.rb_builtin_io_fsync(self)
  end

  # @frozen
  #: (Integer, ?untyped) -> Integer
  def fcntl cmd, arg = 0
    cmd = Primitive.coerce_to(cmd, :long)
    arg = Primitive.coerce_to(arg, :long) if !arg.nil? && arg != true && arg != false && !Primitive.rb_builtin_is_string(arg) && !Primitive.rb_builtin_is_fixnum(arg)
    Primitive.rb_builtin_io_fcntl(self, cmd, arg)
  end

  # @frozen
  #: () -> nil
  def close
    scheduled = Primitive.rb_getiv(self, :__scheduled__)
    unless scheduled.nil? || scheduled.empty?
      __interrupt_scheduled(scheduled)
      Primitive.rb_builtin_io_drop_flush(self)
    end
    scheduler = Fiber.current_scheduler
    closed_by_hook = false
    begin
      if !scheduler.nil? && !closed? && Primitive.rb_respond_to(scheduler, :io_close)
        begin
          Primitive.rb_builtin_io_flush(self)
        ensure
          closed_by_hook = scheduler.io_close(fileno) ? true : false
        end
      end
    ensure
      # Even if the flush or the hook raises.
      res = Primitive.rb_builtin_io_close(self, closed_by_hook)
      $? = Process::Status.new(res[0], res[1]) if res
    end
    nil
  end

  # @frozen
  #: () -> nil
  def close_read
    res = Primitive.rb_builtin_io_close_read(self)
    $? = Process::Status.new(res[0], res[1]) if res
    nil
  end

  # @frozen
  #: () -> nil
  def close_write
    res = Primitive.rb_builtin_io_close_write(self)
    $? = Process::Status.new(res[0], res[1]) if res
    nil
  end

  # @frozen
  #: () -> Integer?
  def pid
    Primitive.rb_builtin_io_pid(self)
  end

  # @frozen
  #: () -> bool
  def closed?
    Primitive.rb_builtin_io_closed(self)
  end

  # @frozen
  #: () -> Integer
  def fileno
    Primitive.rb_builtin_io_fileno(self)
  end
  alias to_i fileno

  # @frozen
  #: () -> IO
  def dup
    copy = Primitive.rb_builtin_io_dup self
    copy.sync = sync
    path = Primitive.rb_getiv(self, :path)
    Primitive.rb_setiv(copy, :path, path) if path
    timeout = Primitive.rb_getiv(self, :timeout)
    Primitive.rb_setiv(copy, :timeout, timeout) if timeout
    copy
  end

  # @frozen
  #: (IO | String, ?String?) -> IO
  def reopen other, mode = nil
    if mode.nil? && (IO === other || (!Primitive.rb_respond_to(other, :to_path) && !Primitive.rb_respond_to(other, :to_str) && Primitive.rb_respond_to(other, :to_io)))
      raise IOError, "closed stream" if closed?
      unless IO === other
        orig_cls = other.class
        other = other.to_io
        raise TypeError, "can't convert #{orig_cls} to IO (#{orig_cls}#to_io gives #{other.class})" unless IO === other
      end
      Primitive.rb_io_reopen(self, other, true)
      Primitive.rb_setiv(self, :sync, other.sync)
      Primitive.rb_setiv(self, :path, other.path)
      return self
    end
    path = File.path(other)
    file = File.open(path, mode || Primitive.rb_io_access_mode(self))
    begin
      Primitive.rb_io_reopen(self, file, false)
      Primitive.rb_setiv(self, :sync, file.sync)
      Primitive.rb_setiv(self, :path, path)
    ensure
      file.close
    end
    self
  end

  # @frozen
  #: (boolish) -> bool
  def sync= val
    raise IOError, "closed stream" if closed?
    Primitive.rb_builtin_io_set_sync(self, val)
    Primitive.rb_setiv(self, :sync, !!val)
  end

  # @frozen
  #: () -> bool
  def sync
    raise IOError, "closed stream" if closed?
    Primitive.rb_getiv(self, :sync) || false
  end

  # @frozen
  #: () -> bool
  def tty?
    Primitive.rb_io_isatty(self)
  end
  alias isatty tty?

  # @frozen
  #: (String, *untyped) -> nil
  def printf format, *args
    format = Primitive.coerce_to(format, :str)
    Primitive.send(self, :write, sprintf(format, *args))
    nil
  end

  # @frozen
  #: () -> IO
  def flush
    Primitive.rb_builtin_io_flush(self)
  end
end

class IO
  # `write` is what an IO subclass overrides to take this output, as in CRuby.
  # @frozen
  #: (*untyped) -> nil
  def puts *args
    if args.length == 0
      Primitive.send(self, :write, "\n")
      return nil
    end
    args.each { |arg| puts_line arg, [] }
    nil
  end

  # One `puts` argument: an Array, or anything with `to_ary`, goes out an element
  # per line. `seen` holds the Arrays being walked, so one inside itself stops.
  # @frozen
  #: (untyped, Array[untyped]) -> nil
  def puts_line arg, seen
    unless Primitive.rb_builtin_is_string(arg)
      ary = if Primitive.rb_builtin_is_array(arg)
        arg
      else
        begin
          arg.to_ary
        rescue NoMethodError
          nil
        end
      end
      if ary
        if seen.any? { |s| s.equal?(ary) }
          Primitive.send(self, :write, "[...]\n")
          return nil
        end
        seen.push ary
        ary.each { |e| puts_line e, seen }
        seen.pop
        return nil
      end
    end
    s = if Primitive.rb_builtin_is_string(arg)
      arg
    else
      res = arg.to_s
      if Primitive.rb_builtin_is_string(res)
        res
      else
        "#<#{arg.class.name}:0x#{sprintf('%016x', Primitive.address_of(arg))}>"
      end
    end
    Primitive.send(self, :write, s)
    unless Primitive.rb_builtin_str_ends_with_nl(s)
      Primitive.send(self, :write, "\n")
    end
    nil
  end
  private :puts_line

  # @frozen
  #: (untyped) -> self
  def << obj
    Primitive.send(self, :write, if Primitive.rb_builtin_is_string(obj) then obj else obj.to_s end)
    self
  end

  # @frozen
  #: (untyped) -> untyped
  def putc obj
    raise IOError, "closed stream" if closed?
    if Primitive.rb_builtin_is_string(obj)
      Primitive.send(self, :write, obj[0, 1])
    else
      n = if obj.is_a?(Integer)
        obj
      elsif Primitive.rb_respond_to(obj, :to_int)
        v = obj.to_int
        raise TypeError, "can't convert #{obj.class} into Integer (#{obj.class}#to_int gives #{v.class})" unless v.is_a?(Integer)
        v
      else
        desc = obj.nil? || obj == true || obj == false ? obj.inspect : obj.class
        raise TypeError, "no implicit conversion of #{desc} into Integer"
      end
      Primitive.send(self, :write, (n & 0xFF).chr)
    end
    obj
  end

  # @frozen
  #: (*untyped) -> nil
  def print *args
    i = 0
    while i < args.length
      Primitive.send(self, :write, args[i])
      i += 1
    end
    nil
  end
end

module Kernel
  # @frozen
  #: (*untyped) -> nil
  def puts(...)
    $stdout.puts(...)
  end

  # @frozen
  #: (*untyped) -> nil
  def print *args
    out = $stdout
    i = 0
    while i < args.length
      Primitive.send(out, :write, args[i])
      i += 1
    end
    nil
  end

  # @frozen
  #: (untyped) -> untyped
  def putc obj
    $stdout.putc(obj)
  end

  # @frozen
  #: (*untyped) -> untyped
  def p *args
    args.each do |arg|
      $stdout.write(arg.inspect)
      $stdout.write("\n")
    end
    if args.length == 0
      nil
    elsif args.length == 1
      args[0]
    else
      args
    end
  end

  #: (*untyped) -> untyped
  def pp *objs
    require "pp"
    pp(*objs)
  end

  # @frozen
  #: (*untyped, **untyped) -> String?
  def gets *args, **opts
    opts.empty? ? ARGF.gets(*args) : ARGF.gets(*args, **opts)
  end

  # @frozen
  #: (*untyped, **untyped) -> String
  def readline *args, **opts
    opts.empty? ? ARGF.readline(*args) : ARGF.readline(*args, **opts)
  end

  # @frozen
  #: (*untyped, **untyped) -> Array[String]
  def readlines *args, **opts
    opts.empty? ? ARGF.readlines(*args) : ARGF.readlines(*args, **opts)
  end

  # @frozen
  #: (Array[IO]?, ?Array[IO]?, ?Array[IO]?, ?Numeric?) -> Array[Array[IO]]?
  def select reads, writes = nil, excepts = nil, timeout = nil
    IO.select(reads, writes, excepts, timeout)
  end

  module_function :puts, :print, :putc, :p, :pp, :gets, :readline, :readlines, :select
end

module Warning
  @categories = { deprecated: false, experimental: true, performance: false, strict_unused_block: false }.freeze

  #: (String, ?category: Symbol?) -> nil
  def warn message, category: nil
    unless Primitive.rb_builtin_is_string(message)
      name = nil.equal?(message) || true.equal?(message) || false.equal?(message) ? message.inspect : Primitive.rb_obj_class(message)
      raise TypeError, "wrong argument type #{name} (expected String)"
    end
    return nil unless nil.equal?(category) || ::Warning[category]
    $stderr.write message
    nil
  end

  extend Warning

  # @frozen
  #: () -> Array[Symbol]
  def self.categories
    @categories.keys
  end

  # @frozen
  #: (Symbol) -> bool
  def self.[] category
    @categories[check_category(category)]
  end

  # @frozen
  #: (Symbol, untyped) -> untyped
  def self.[]= category, enabled
    cat = check_category(category)
    @categories = @categories.merge(cat => (enabled ? true : false)).freeze
    enabled
  end

  #: (untyped) -> Symbol
  def self.check_category category
    unless ::Symbol === category
      name = nil.equal?(category) || true.equal?(category) || false.equal?(category) ? category.inspect : Primitive.rb_obj_class(category)
      raise TypeError, "wrong argument type #{name} (expected Symbol)"
    end
    raise ArgumentError, "unknown category: #{category}" unless @categories.key?(category)
    category
  end
  private_class_method :check_category

  #: (Module, Symbol, String?, Integer?) -> nil
  def self.deprecated_constant owner, name, path, line
    return nil if $VERBOSE.nil? || !@categories[:deprecated]
    prefix = owner.equal?(Object) ? "" : owner.to_s
    emit_category :deprecated, "constant #{prefix}::#{name} is deprecated", path, line
  end
  private_class_method :deprecated_constant

  #: (Symbol, String, String?, Integer?) -> nil
  def self.emit_category category, message, path, line
    loc = if path
      line ? "#{path}:#{line}: " : "#{path}: "
    else
      ""
    end
    ::Warning.warn "#{loc}warning: #{message}\n", category: category
    nil
  end
  private_class_method :emit_category
end

module Kernel
  #: (*untyped, ?uplevel: untyped, ?category: untyped) -> nil
  def warn *msgs, uplevel: nil, category: nil
    return nil if $VERBOSE.nil?
    return nil if msgs.empty?
    unless category.nil? || category.is_a?(Symbol)
      raise TypeError, "#{category.inspect} is not a symbol nor a string" unless Primitive.rb_respond_to(category, :to_sym)
      category = category.to_sym
    end
    return nil unless nil.equal?(category) || ::Warning[category]

    str = if uplevel.nil?
      ""
    else
      level = Primitive.coerce_to(uplevel, :long)
      raise ArgumentError, "negative level (#{level})" if level < 0
      loc = Primitive.rb_caller_locations(level + 1, true)
      loc ? "#{loc[0]}:#{loc[1]}: warning: " : "warning: "
    end
    msgs.flatten.each do |msg|
      s = if Primitive.rb_builtin_is_string(msg) then msg else msg.to_s end
      str += s
      str += "\n" unless Primitive.rb_builtin_str_ends_with_nl(s)
    end
    ::Warning.warn str, category: category
    nil
  end

  module_function :warn

  # @frozen
  #: (*untyped) -> nil
  def printf *args
    return nil if args.empty?
    out = Primitive.rb_builtin_is_string(args[0]) ? $stdout : args.shift
    out.write(sprintf(*args))
    nil
  end

  module_function :printf

  #: (untyped) -> String
  def ` cmd
    cmd = Primitive.coerce_to(cmd, :str)
    name, program, argv = IO.__send__(:__exec_command, cmd, [])
    io = IO.__send__(:__exec_options, {}, [1]) do |options|
      IO.__send__(:__exec_start, IO, program, argv, nil, "r", options, { exec: name })
    end
    begin
      io.read
    ensure
      io.close
    end
  end

  module_function :`

  # @frozen
  #: (*untyped, ?exception: untyped, **untyped) -> bool?
  def system *args, exception: false, **opts
    unless exception == true || exception == false || exception.nil?
      raise ArgumentError, "expected true or false as exception: #{exception.inspect}"
    end
    __run_command(args, exception == true, opts, :system)
  end

  # @frozen
  #: (*untyped, **untyped) -> Integer
  def spawn *args, **opts
    __run_command(args, true, opts, :spawn)
  end

  #: (Array, bool, Hash, Symbol, ?Integer?) -> (Integer | bool | nil)
  def __run_command args, exception, opts, mode, tty = nil
    if args.size >= 2 && (args[0].is_a?(Hash) || Primitive.rb_respond_to(args[0], :to_hash))
      env = args.shift
      env = env.to_hash unless env.is_a?(Hash)
    end
    if opts.empty? && !args.empty? && (args[-1].is_a?(Hash) || Primitive.rb_respond_to(args[-1], :to_hash))
      h = args.pop
      opts = h.is_a?(Hash) ? h : h.to_hash
    end
    raise ArgumentError, "wrong number of arguments (given 0, expected 1+)" if args.empty?

    env_pairs = IO.__send__(:__exec_env, env) if env
    path = env_pairs.each_slice(2).to_h["PATH"] if env_pairs
    name, program, argv = IO.__send__(:__exec_command, args.shift, args, path)
    pid = IO.__send__(:__exec_options, opts, [], tty) do |options|
      # `system` always blames the program.
      names = Hash.new(name) if mode == :system
      names ||= { exec: name, chdir: options[0] }
      IO.__send__(:__exec_start, IO, program, argv, env_pairs, mode == :exec ? false : nil, options, names)
    rescue SystemCallError
      raise if exception
      return nil
    end
    return pid if mode == :spawn
    Process.waitpid(pid)
    return true if $?.success?
    if exception
      raise RuntimeError, "Command failed with exit #{$?.exitstatus}: #{name}" if $?.exited?
      raise RuntimeError, "Command failed with SIG#{Signal.signame($?.termsig)} (signal #{$?.termsig}): #{name}"
    end
    false
  end

  # @frozen
  #: (*untyped, **untyped) -> bot
  def exec *args, **opts
    __run_command(args, true, opts, :exec)
  end

  # @frozen
  #: (untyped, *untyped, **untyped) ?{ (untyped) -> untyped } -> untyped
  def open name, *rest, **opts, &block
    if Primitive.rb_respond_to(name, :to_open)
      io = opts.empty? ? name.to_open(*rest) : name.to_open(*rest, **opts)
      return io unless block
      begin
        return yield(io)
      ensure
        io.close if Primitive.rb_respond_to(io, :close)
      end
    end
    raise ArgumentError, "wrong number of arguments (given #{rest.size + 1}, expected 1..3)" if rest.size > 2
    path = File.path(name)
    mode = rest[0]
    perm = rest[1].nil? ? 0o666 : rest[1]
    if opts.empty?
      File.open(path, mode, perm, &block)
    else
      File.open(path, mode, perm, **opts, &block)
    end
  end

  module_function :open, :system, :exec, :spawn
  private :__run_command
end

STDERR.sync = true
