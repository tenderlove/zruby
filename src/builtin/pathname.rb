class Pathname
  VERSION = "0.4.0"

  attr_reader :path
  protected :path

  # @frozen
  #: (untyped) -> void
  def initialize path
    s = File.path(path)
    raise ArgumentError, "path name contains null byte" if s.include?("\0")
    @path = s.dup
  rescue TypeError
    raise TypeError, "Pathname.new requires a String, #to_path or #to_str", cause: nil
  end

  # @frozen
  #: () -> self
  def freeze
    super
    @path.freeze
    self
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    return false unless Pathname === other
    other.path == @path
  end
  alias === ==
  alias eql? ==

  # @frozen
  #: () -> Integer
  def hash
    @path.hash
  end

  # Compare byte-by-byte with '/' treated as NUL so '/' sorts before any other byte.
  # @frozen
  #: (untyped) -> Integer?
  def <=> other
    return nil unless Pathname === other
    s1 = @path
    s2 = other.path
    len1 = s1.bytesize
    len2 = s2.bytesize
    lim = len1 < len2 ? len1 : len2
    i = 0
    while i < lim
      c1 = s1.getbyte(i)
      c2 = s2.getbyte(i)
      c1 = 0 if c1 == 47
      c2 = 0 if c2 == 47
      return c1 < c2 ? -1 : 1 if c1 != c2
      i += 1
    end
    len1 <=> len2
  end

  # @frozen
  #: () -> String
  def to_s
    @path.dup
  end
  alias to_path to_s

  # @frozen
  #: () -> String
  def inspect
    "#<#{self.class}:#{@path}>"
  end

  # @frozen
  #: (*untyped) ?{ (String) -> untyped } -> instance
  def sub *args, &block
    str = block ? @path.sub(*args, &block) : @path.sub(*args)
    self.class.new(str)
  end

  # @frozen
  #: (String) -> instance
  def sub_ext repl
    path = @path
    dot, = ext_bounds(path)
    base = dot ? path.byteslice(0, dot) : path.dup
    self.class.new(base + repl)
  end

  # @frozen
  #: () -> bool
  def root?
    return false if @path.empty?
    i = 0
    len = @path.bytesize
    while i < len
      return false unless @path.getbyte(i) == 47
      i += 1
    end
    true
  end

  # @frozen
  #: () -> bool
  def absolute?
    !@path.empty? && @path.getbyte(0) == 47
  end

  # @frozen
  #: () -> bool
  def relative?
    !absolute?
  end

  # @frozen
  #: (?mode: Integer?) -> self
  def mkpath mode: nil
    path = @path == "/" ? @path : @path.chomp("/")
    stack = []
    until File.directory?(path) || (p_dir = File.dirname(path)) == path
      stack.push path
      path = p_dir
    end
    stack.reverse_each do |dir|
      dir = dir == "/" ? dir : dir.chomp("/")
      begin
        if mode
          Dir.mkdir dir, mode
          File.chmod mode, dir
        else
          Dir.mkdir dir
        end
      rescue SystemCallError
        raise unless File.directory?(dir)
      end
    end
    self
  end

  # @frozen
  #: (?bool) -> instance
  def cleanpath consider_symlink = false
    if consider_symlink
      cleanpath_conservative
    else
      cleanpath_aggressive
    end
  end

  # @frozen
  #: () -> Pathname
  def parent
    self + ".."
  end

  # @frozen
  #: () -> bool
  def mountpoint?
    stat1 = lstat
    stat2 = parent.lstat
    stat1.dev != stat2.dev || stat1.ino == stat2.ino
  rescue Errno::ENOENT
    false
  end

  # @frozen
  #: () ?{ (String) -> void } -> untyped
  def each_filename
    return to_enum(:each_filename) unless block_given?
    _, names = split_names(@path)
    names.each { |filename| yield filename }
    nil
  end

  # @frozen
  #: () ?{ (instance) -> void } -> untyped
  def descend
    return to_enum(:descend) unless block_given?
    vs = []
    ascend { |v| vs << v }
    vs.reverse_each { |v| yield v }
    nil
  end

  # @frozen
  #: () ?{ (instance) -> void } -> untyped
  def ascend
    return to_enum(:ascend) unless block_given?
    path = @path
    yield self
    while r = chop_basename(path)
      path, = r
      break if path.empty?
      yield self.class.new(del_trailing_separator(path))
    end
    nil
  end

  # @frozen
  #: (untyped) -> Pathname
  def + other
    other = Pathname.new(other) unless Pathname === other
    Pathname.new(plus(@path, other.path))
  end
  alias / +

  # @frozen
  #: (*untyped) -> Pathname
  def join *args
    return self if args.empty?
    result = args.pop
    result = Pathname.new(result) unless Pathname === result
    return result if result.absolute?
    args.reverse_each do |arg|
      arg = Pathname.new(arg) unless Pathname === arg
      result = arg + result
      return result if result.absolute?
    end
    self + result
  end

  # @frozen
  #: (?bool) -> Array[instance]
  def children with_directory = true
    with_directory = false if @path == "."
    result = Dir.children(@path)
    if with_directory
      result.map! { |e| self.class.new(File.join(@path, e)) }
    else
      result.map! { |e| self.class.new(e) }
    end
    result
  end

  # @frozen
  #: (?bool) ?{ (instance) -> void } -> untyped
  def each_child with_directory = true, &b
    children(with_directory).each(&b)
  end

  # @frozen
  #: (untyped) -> Pathname
  def relative_path_from base_directory
    base_directory = Pathname.new(base_directory) unless base_directory.is_a?(Pathname)
    dest_directory = cleanpath.path
    base_directory = base_directory.cleanpath.path
    dest_prefix = dest_directory
    dest_names = []
    while r = chop_basename(dest_prefix)
      dest_prefix, basename = r
      dest_names.unshift basename if basename != "."
    end
    base_prefix = base_directory
    base_names = []
    while r = chop_basename(base_prefix)
      base_prefix, basename = r
      base_names.unshift basename if basename != "."
    end
    unless same_paths?(dest_prefix, base_prefix)
      raise ArgumentError, "different prefix: #{dest_prefix.inspect} and #{base_directory.inspect}"
    end
    while !dest_names.empty? &&
          !base_names.empty? &&
          same_paths?(dest_names.first, base_names.first)
      dest_names.shift
      base_names.shift
    end
    if base_names.include?("..")
      raise ArgumentError, "base_directory has ..: #{base_directory.inspect}"
    end
    base_names.fill("..")
    relpath_names = base_names + dest_names
    if relpath_names.empty?
      Pathname.new(".")
    else
      Pathname.new(File.join(*relpath_names))
    end
  end

  # @frozen
  #: (*untyped, **untyped) ?{ (String) -> void } -> untyped
  def each_line *args, **kwargs, &block
    File.foreach(@path, *args, **kwargs, &block)
  end

  # @frozen
  #: (*untyped, **untyped) -> String?
  def read *args, **kwargs
    File.read(@path, *args, **kwargs)
  end

  # @frozen
  #: (*untyped) -> String?
  def binread *args
    File.binread(@path, *args)
  end

  # @frozen
  #: (*untyped, **untyped) -> Array[String]
  def readlines *args, **kwargs
    File.readlines(@path, *args, **kwargs)
  end

  # @frozen
  #: (*untyped) -> Integer
  def sysopen *args
    File.sysopen(@path, *args)
  end

  # @frozen
  #: (*untyped, **untyped) -> Integer
  def write *args, **kwargs
    File.write(@path, *args, **kwargs)
  end

  # @frozen
  #: (*untyped, **untyped) -> Integer
  def binwrite *args, **kwargs
    File.binwrite(@path, *args, **kwargs)
  end

  # @frozen
  #: () -> Time
  def atime
    File.atime(@path)
  end

  # @frozen
  #: () -> Time
  def birthtime
    File.birthtime(@path)
  end

  # @frozen
  #: () -> Time
  def ctime
    File.ctime(@path)
  end

  # @frozen
  #: () -> Time
  def mtime
    File.mtime(@path)
  end

  # @frozen
  #: (Integer) -> Integer
  def chmod mode
    File.chmod(mode, @path)
  end

  # @frozen
  #: (Integer?, Integer?) -> Integer
  def chown owner, group
    File.chown(owner, group, @path)
  end

  # @frozen
  #: (String, ?Integer) -> bool
  def fnmatch pattern, flags = 0
    File.fnmatch(pattern, @path, flags)
  end

  # @frozen
  #: (String, ?Integer) -> bool
  def fnmatch? pattern, flags = 0
    File.fnmatch?(pattern, @path, flags)
  end

  # @frozen
  #: () -> String
  def ftype
    File.lstat(@path).ftype
  end

  # @frozen
  #: (untyped) -> Integer
  def make_link old
    File.link(old, @path)
  end

  # @frozen
  #: (*untyped, **untyped) ?{ (File) -> untyped } -> untyped
  def open *args, **kwargs, &block
    File.open(@path, *args, **kwargs, &block)
  end

  # @frozen
  #: () -> instance
  def readlink
    self.class.new(File.readlink(@path))
  end

  # @frozen
  #: (untyped) -> Integer
  def rename to
    File.rename(@path, to)
  end

  # @frozen
  #: () -> File::Stat
  def stat
    File.stat(@path)
  end

  # @frozen
  #: () -> File::Stat
  def lstat
    File.lstat(@path)
  end

  # @frozen
  #: (untyped) -> Integer
  def make_symlink old
    File.symlink(old, @path)
  end

  # @frozen
  #: (Integer) -> Integer
  def truncate length
    File.truncate(@path, length)
  end

  # @frozen
  #: ((Time | Numeric)?, (Time | Numeric)?) -> Integer
  def utime atime, mtime
    File.utime(atime, mtime, @path)
  end

  # @frozen
  #: (*untyped) -> instance
  def basename *args
    self.class.new(File.basename(@path, *args))
  end

  # @frozen
  #: () -> instance
  def dirname
    self.class.new(File.dirname(@path))
  end

  # @frozen
  #: () -> String
  def extname
    dot, end_idx = ext_bounds(@path)
    return "" if dot.nil?
    @path.byteslice(dot, end_idx - dot)
  end

  # @frozen
  #: (*untyped) -> instance
  def expand_path *args
    self.class.new(File.expand_path(@path, *args))
  end

  # @frozen
  #: () -> Array[instance]
  def split
    array = File.split(@path)
    raise TypeError, "wrong argument type nil (expected Array)" unless Array === array
    array.map { |f| self.class.new(f) }
  end

  # @frozen
  #: (?untyped) -> instance
  def realpath basedir = nil
    self.class.new(basedir.nil? ? File.realpath(@path) : File.realpath(@path, basedir))
  end

  # @frozen
  #: (?untyped) -> instance
  def realdirpath basedir = nil
    self.class.new(basedir.nil? ? File.realpath(@path) : File.realpath(@path, basedir))
  rescue Errno::ENOENT
    dir = File.dirname(@path)
    base = File.basename(@path)
    real_dir = basedir.nil? ? File.realpath(dir) : File.realpath(dir, basedir)
    self.class.new(File.join(real_dir, base))
  end

  # @frozen
  #: () -> bool
  def blockdev?
    File.stat(@path).blockdev?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> bool
  def chardev?
    File.stat(@path).chardev?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> bool
  def empty?
    if File.directory?(@path)
      Dir.empty?(@path)
    else
      File.zero?(@path)
    end
  end

  # @frozen
  #: () -> bool
  def executable?
    File.executable?(@path)
  end

  # @frozen
  #: () -> bool
  def executable_real?
    File.executable_real?(@path)
  end

  # @frozen
  #: () -> bool
  def exist?
    File.exist?(@path)
  end

  # @frozen
  #: () -> bool
  def grpowned?
    File.stat(@path).grpowned?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> bool
  def directory?
    File.directory?(@path)
  end

  # @frozen
  #: () -> bool
  def file?
    File.file?(@path)
  end

  # @frozen
  #: () -> bool
  def pipe?
    File.stat(@path).pipe?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> bool
  def socket?
    File.stat(@path).socket?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> bool
  def owned?
    File.stat(@path).owned?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> bool
  def readable?
    File.readable?(@path)
  end

  # @frozen
  #: () -> Integer?
  def world_readable?
    File.stat(@path).world_readable?
  rescue SystemCallError
    nil
  end

  # @frozen
  #: () -> bool
  def readable_real?
    File.readable_real?(@path)
  end

  # @frozen
  #: () -> bool
  def setuid?
    File.stat(@path).setuid?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> bool
  def setgid?
    File.stat(@path).setgid?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> Integer
  def size
    File.size(@path)
  end

  # @frozen
  #: () -> Integer?
  def size?
    File.stat(@path).size?
  rescue SystemCallError
    nil
  end

  # @frozen
  #: () -> bool
  def sticky?
    File.stat(@path).sticky?
  rescue SystemCallError
    false
  end

  # @frozen
  #: () -> bool
  def symlink?
    File.symlink?(@path)
  end

  # @frozen
  #: () -> bool
  def writable?
    File.writable?(@path)
  end

  # @frozen
  #: () -> Integer?
  def world_writable?
    File.stat(@path).world_writable?
  rescue SystemCallError
    nil
  end

  # @frozen
  #: () -> bool
  def writable_real?
    File.writable_real?(@path)
  end

  # @frozen
  #: () -> bool
  def zero?
    File.zero?(@path)
  end

  # @frozen
  #: (*untyped, **untyped) -> Array[instance]
  #: (*untyped, **untyped) { (instance) -> void } -> nil
  def self.glob *args, **kwargs
    if block_given?
      Dir.glob(*args, **kwargs) { |f| yield new(f) }
    else
      Dir.glob(*args, **kwargs).map { |f| new(f) }
    end
  end

  # @frozen
  #: (*untyped, **untyped) -> Array[Pathname]
  #: (*untyped, **untyped) { (Pathname) -> void } -> nil
  def glob *args, **kwargs
    if block_given?
      Dir.glob(*args, **kwargs, base: @path) { |f| yield self + f }
    else
      Dir.glob(*args, **kwargs, base: @path).map { |f| self + f }
    end
  end

  # @frozen
  #: () -> instance
  def self.getwd
    new(Dir.getwd)
  end

  class << self
    alias pwd getwd
  end

  # @frozen
  #: () -> Array[instance]
  def entries
    Dir.entries(@path).map { |f| self.class.new(f) }
  end

  # @frozen
  #: () ?{ (instance) -> void } -> untyped
  def each_entry
    return to_enum(:each_entry) unless block_given?
    Dir.foreach(@path) { |f| yield self.class.new(f) }
    nil
  end

  # @frozen
  #: (*untyped) -> Integer
  def mkdir *args
    Dir.mkdir(@path, *args)
  end

  # @frozen
  #: () -> Integer
  def rmdir
    Dir.rmdir(@path)
  end

  # @frozen
  #: () ?{ (Dir) -> untyped } -> untyped
  def opendir &block
    Dir.open(@path, &block)
  end

  # @frozen
  #: () -> Integer
  def unlink
    Dir.unlink @path
  rescue Errno::ENOTDIR
    File.unlink @path
  end
  alias delete unlink

  undef =~ if Kernel.method_defined?(:=~)

  private

  # @frozen
  #: (String) -> Array[Integer?]
  def ext_bounds path
    end_idx = path.bytesize
    end_idx -= 1 while end_idx > 0 && path.getbyte(end_idx - 1) == 47
    start_idx = end_idx
    start_idx -= 1 while start_idx > 0 && path.getbyte(start_idx - 1) != 47
    dot = nil
    i = end_idx - 1
    while i > start_idx
      if path.getbyte(i) == 46
        dot = i
        break
      end
      i -= 1
    end
    if dot
      j = start_idx
      j += 1 while j < dot && path.getbyte(j) == 46
      dot = nil if j == dot
    end
    [dot, end_idx]
  end

  # @frozen
  #: (String, String) -> bool
  def same_paths? a, b
    a == b
  end

  # @frozen
  #: (String) -> bool
  def has_separator? path
    path.include?("/")
  end

  # @frozen
  #: (String) -> Array[String]?
  def chop_basename path
    end_idx = path.bytesize
    end_idx -= 1 while end_idx > 0 && path.getbyte(end_idx - 1) == 47
    return nil if end_idx == 0
    start_idx = end_idx
    start_idx -= 1 while start_idx > 0 && path.getbyte(start_idx - 1) != 47
    [path.byteslice(0, start_idx), path.byteslice(start_idx, end_idx - start_idx)]
  end

  # @frozen
  #: (String) -> Array[untyped]
  def split_names path
    len = path.bytesize
    root = 0
    root += 1 while root < len && path.getbyte(root) == 47
    pre = path.byteslice(0, root)
    names = []
    i = root
    while i < len
      j = i
      j += 1 while j < len && path.getbyte(j) != 47
      names << path.byteslice(i, j - i) if j > i
      i = j
      i += 1 while i < len && path.getbyte(i) == 47
    end
    [pre, names]
  end

  # @frozen
  #: (String) -> bool
  def has_trailing_separator? path
    end_idx = path.bytesize
    return false if end_idx == 0 || path.getbyte(end_idx - 1) != 47
    i = end_idx
    i -= 1 while i > 0 && path.getbyte(i - 1) == 47
    i > 0
  end

  # @frozen
  #: (String) -> String
  def add_trailing_separator path
    return path if path.empty? || path.getbyte(path.bytesize - 1) == 47
    path + "/"
  end

  # @frozen
  #: (String) -> String
  def del_trailing_separator path
    len = path.bytesize
    return path if len == 0
    tail = len
    tail -= 1 while tail > 0 && path.getbyte(tail - 1) == 47
    return path if tail == len
    tail = 1 if tail == 0
    path.byteslice(0, tail)
  end

  # @frozen
  #: (String, String) -> String
  def prepend_prefix prefix, relpath
    if relpath.empty?
      File.dirname(prefix)
    elsif has_separator?(prefix)
      add_trailing_separator(File.dirname(prefix)) + relpath
    else
      prefix + relpath
    end
  end

  # @frozen
  #: () -> instance
  def cleanpath_aggressive
    names = []
    pre = @path
    while r = chop_basename(pre)
      pre, base = r
      case base
      when "."
      when ".."
        names.unshift base
      else
        if names[0] == ".."
          names.shift
        else
          names.unshift base
        end
      end
    end
    if has_separator?(File.basename(pre))
      names.shift while names[0] == ".."
    end
    self.class.new(prepend_prefix(pre, File.join(*names)))
  end

  # @frozen
  #: () -> instance
  def cleanpath_conservative
    path = @path
    names = []
    pre = path
    while r = chop_basename(pre)
      pre, base = r
      names.unshift base if base != "."
    end
    if has_separator?(File.basename(pre))
      names.shift while names[0] == ".."
    end
    if names.empty?
      self.class.new(File.dirname(pre))
    else
      if names.last != ".." && File.basename(path) == "."
        names << "."
      end
      result = prepend_prefix(pre, File.join(*names))
      if names.last != "." && names.last != ".." && has_trailing_separator?(path)
        self.class.new(add_trailing_separator(result))
      else
        self.class.new(result)
      end
    end
  end

  # @frozen
  #: (String, String) -> String
  def plus path1, path2
    prefix2 = path2
    index_list2 = []
    basename_list2 = []
    while r2 = chop_basename(prefix2)
      prefix2, basename2 = r2
      index_list2.unshift prefix2.length
      basename_list2.unshift basename2
    end
    return path2 if prefix2 != ""
    prefix1 = path1
    while true
      while !basename_list2.empty? && basename_list2.first == "."
        index_list2.shift
        basename_list2.shift
      end
      break unless r1 = chop_basename(prefix1)
      prefix1, basename1 = r1
      next if basename1 == "."
      if basename1 == ".." || basename_list2.empty? || basename_list2.first != ".."
        prefix1 = prefix1 + basename1
        break
      end
      index_list2.shift
      basename_list2.shift
    end
    r1 = chop_basename(prefix1)
    if !r1 && (r1 = has_separator?(File.basename(prefix1)))
      while !basename_list2.empty? && basename_list2.first == ".."
        index_list2.shift
        basename_list2.shift
      end
    end
    if !basename_list2.empty?
      suffix2 = path2[index_list2.first..-1]
      r1 ? File.join(prefix1, suffix2) : prefix1 + suffix2
    else
      r1 ? prefix1 : File.dirname(prefix1)
    end
  end
end

module Kernel
  # @frozen
  #: (untyped) -> Pathname
  def Pathname path
    return path if Pathname === path
    Pathname.new(path)
  end
  module_function :Pathname
end
