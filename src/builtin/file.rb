class File < IO
  module Constants
    RDONLY, WRONLY, RDWR, APPEND, CREAT, EXCL, NONBLOCK, TRUNC = Primitive.rb_file_oflags
    # Windows-only flags, 0 everywhere else.
    BINARY = 0
    SHARE_DELETE = 0
  end

  # @frozen
  #: (String | Integer, ?(String | Integer), ?Integer, **untyped) -> self
  def initialize path, mode = (mode_omitted = true; "r"), perm = 0o666, **opts
    raise ArgumentError, "mode specified twice" if !mode_omitted && !mode.nil? && !opts[:mode].nil?
    mode = opts[:mode] if (mode_omitted || mode.nil?) && opts.key?(:mode)
    if path.is_a?(Integer) || (!path.is_a?(String) && !Primitive.rb_respond_to(path, :to_path) && !Primitive.rb_respond_to(path, :to_str) && Primitive.rb_respond_to(path, :to_int))
      fd = Primitive.coerce_to(path, :long)
      mode = "r" if mode.nil?
      mode = Primitive.coerce_to(mode, :str) unless Primitive.rb_builtin_is_fixnum(mode)
      autoclose = opts.fetch(:autoclose, true)
      Primitive.rb_builtin_io_for_fd(self, fd, mode, autoclose, -1)
      begin
        Primitive.rb_builtin_io_apply_open_opts(self, mode, opts)
        path_opt = opts[:path]
        @path = Primitive.coerce_to(path_opt, :str).dup.freeze unless path_opt.nil?
      rescue Exception
        Primitive.rb_builtin_io_set_autoclose(self, false)
        raise
      end
    else
      path = File.path(path)
      mode = "r" if mode.nil?
      perm = opts.fetch(:perm, perm)
      perm = 0o666 if perm.nil?
      mode = Primitive.coerce_to(mode, :str) unless Primitive.rb_builtin_is_fixnum(mode)
      perm = Primitive.coerce_to(perm, :long)
      Primitive.rb_builtin_file_open(path, mode, perm, self)
      Primitive.rb_builtin_io_apply_open_opts(self, mode, opts)
      @path = path.dup.freeze
    end
    self
  end

  # @frozen
  #: (String | Integer, ?(String | Integer), ?Integer, **untyped) ?{ (File) -> untyped } -> (File | untyped)
  def self.open path, mode = nil, perm = 0o666, **opts
    f = new(path, mode, perm, **opts)
    return f unless block_given?
    begin
      yield f
    ensure
      f.close
    end
  end

  # @frozen
  #: (String) -> String
  def self.dirname path
    Primitive.rb_file_dirname path_of(path)
  end

  # @frozen
  #: (String, ?String?) -> String
  def self.basename path, suffix = nil
    path = path_of path
    suffix = path_of suffix unless suffix.nil?
    Primitive.rb_file_basename path, suffix
  end

  # @frozen
  #: (String) -> [String, String]
  def self.split path
    [dirname(path), basename(path)]
  end

  # @frozen
  #: (*untyped) -> String
  def self.join(*names)
    join_list(names, [])
  end

  class << self
    private

    # @frozen
    #: (Array[untyped], Array[untyped]) -> String
    def join_list(names, seen)
      raise ArgumentError, "recursive array" if seen.any? { |a| a.equal?(names) }
      seen << names

      result = +""
      i = 0
      while i < names.size
        name = names[i]
        name = if Primitive.rb_builtin_is_string(name)
          name
        elsif Primitive.rb_builtin_is_array(name)
          join_list(name, seen)
        else
          path_of(name)
        end

        if i > 0
          if name.byteslice(0, 1) == "/"
            # The name brings its own separators, so the result's trailing ones go.
            cut = result.bytesize
            cut -= 1 while cut > 0 && result.byteslice(cut - 1, 1) == "/"
            result = result.byteslice(0, cut)
          elsif result.bytesize == 0 || result.byteslice(result.bytesize - 1, 1) != "/"
            result << "/"
          end
        end
        result << name
        i += 1
      end

      seen.pop
      result
    end

    # @frozen
    #: ((Time | Numeric)?) -> Integer?
    def utime_ns time
      return nil if time.nil?
      return Primitive.send(time, :epoch_ns) if time.is_a?(Time)
      (time * 1_000_000_000).to_i
    end

    # `to_path`, then `to_str`, like CRuby's `rb_get_path`.
    # @frozen
    #: (untyped) -> String
    def path_of(obj)
      obj = obj.to_path if Primitive.rb_respond_to(obj, :to_path)
      path = Primitive.coerce_to(obj, :str)
      raise ArgumentError, "path name contains null byte" if path.include?("\0")
      path
    end
  end

  # @frozen
  #: (untyped) -> String
  def self.path path
    path_of(path)
  end

  # @frozen
  #: (untyped, ?untyped) -> String
  def self.expand_path(path, *rest)
    base = rest[0].nil? ? nil : path_of(rest[0])
    Primitive.rb_file_expand_path(path_of(path), base, true)
  end

  # @frozen
  #: (untyped, ?untyped) -> String
  def self.absolute_path path, dir = nil
    Primitive.rb_file_expand_path(path_of(path), dir.nil? ? nil : absolute_path(dir), false)
  end

  # @frozen
  #: (untyped) -> bool
  def self.absolute_path? path
    path_of(path).start_with?("/")
  end

  # @frozen
  #: (untyped, ?untyped) -> String
  def self.realpath path, basedir = nil
    Primitive.rb_file_realpath(path_of(path), basedir.nil? ? nil : path_of(basedir))
  end

  # @frozen
  #: (String) -> File::Stat
  def self.stat path
    Stat.new path_of(path)
  end

  # @frozen
  #: (untyped) -> File::Stat
  def self.lstat path
    st = Stat.allocate
    Primitive.send(st, :load, Primitive.rb_file_stat(path_of(path), false))
    st
  end

  # @frozen
  #: (untyped, untyped) -> Integer
  def self.link old_name, new_name
    Primitive.rb_file_link(path_of(old_name), path_of(new_name), false)
  end

  # @frozen
  #: (untyped, ?Integer) -> Integer
  def self.mkfifo path, mode = 0o666
    Primitive.rb_file_mkfifo(path_of(path), Primitive.coerce_to(mode, :long))
  end

  # Times are a Time, seconds since the epoch, or nil for now.
  # @frozen
  #: ((Time | Numeric)?, (Time | Numeric)?, *untyped) -> Integer
  def self.utime atime, mtime, *paths
    a = utime_ns(atime)
    m = utime_ns(mtime)
    paths.each { |path| Primitive.rb_file_utime(path_of(path), a, m) }
    paths.size
  end

  # @frozen
  #: (String | IO) -> Integer
  def self.size file
    file = path_of(file) unless file.is_a?(IO)
    Stat.new(file).size
  end

  # @frozen
  #: (untyped) -> bool
  def self.zero? file
    return false unless exist?(file)
    size(file) == 0
  end

  # @frozen
  #: (untyped) -> Integer?
  def self.size? file
    return nil unless exist?(file)
    n = size(file)
    n == 0 ? nil : n
  end

  # @frozen
  #: (String | IO) -> Time
  def self.atime file
    Stat.new(file.is_a?(IO) ? file : path_of(file)).atime
  end

  # @frozen
  #: (String | IO) -> Time
  def self.mtime file
    Stat.new(file.is_a?(IO) ? file : path_of(file)).mtime
  end

  # @frozen
  #: (String | IO) -> Time
  def self.ctime file
    Stat.new(file.is_a?(IO) ? file : path_of(file)).ctime
  end

  # @frozen
  #: (String | IO) -> Time
  def self.birthtime file
    Stat.new(file.is_a?(IO) ? file : path_of(file)).birthtime
  end

  # @frozen
  #: (String | IO, String | IO) -> bool
  def self.identical? file1, file2
    return false unless exist?(file1) && exist?(file2)
    s1 = stat file1
    s2 = stat file2
    s1.dev == s2.dev && s1.ino == s2.ino
  end

  # @frozen
  #: (untyped) -> bool
  def self.exist?(file)
    file = path_of(file) unless file.is_a?(IO)
    !Primitive.rb_file_stat_mode(file, true).nil?
  end

  # @frozen
  #: (untyped) -> bool
  def self.file?(file)
    file = path_of(file) unless file.is_a?(IO)
    mode = Primitive.rb_file_stat_mode(file, true)
    return false if mode.nil?
    (mode & Stat::S_IFMT) == Stat::S_IFREG
  end

  # @frozen
  #: (untyped) -> bool
  def self.readable? file
    Primitive.rb_file_access(path_of(file), 4, true)
  end

  # @frozen
  #: (untyped) -> bool
  def self.readable_real? file
    Primitive.rb_file_access(path_of(file), 4, false)
  end

  # @frozen
  #: (untyped) -> bool
  def self.writable? file
    Primitive.rb_file_access(path_of(file), 2, true)
  end

  # @frozen
  #: (untyped) -> bool
  def self.writable_real? file
    Primitive.rb_file_access(path_of(file), 2, false)
  end

  # @frozen
  #: (untyped) -> bool
  def self.executable? file
    Primitive.rb_file_access(path_of(file), 1, true)
  end

  # @frozen
  #: (untyped) -> bool
  def self.executable_real? file
    Primitive.rb_file_access(path_of(file), 1, false)
  end

  # @frozen
  #: (*untyped) -> Integer
  def self.unlink *paths
    paths.each { |path| Primitive.rb_file_unlink(path_of(path)) }
    paths.size
  end

  class << self
    alias delete unlink
  end

  # @frozen
  #: (untyped, untyped) -> Integer
  def self.rename old_name, new_name
    Primitive.rb_file_rename(path_of(old_name), path_of(new_name))
  end

  # @frozen
  #: (Integer, *untyped) -> Integer
  def self.chmod mode, *paths
    mode = Primitive.coerce_to(mode, :long)
    paths.each { |path| Primitive.rb_file_chmod(path_of(path), mode) }
    paths.size
  end

  # A nil or -1 id leaves that one alone.
  # @frozen
  #: (Integer?, Integer?, *untyped) -> Integer
  def self.chown owner, group, *paths
    owner = owner.nil? ? -1 : Primitive.coerce_to(owner, :long)
    group = group.nil? ? -1 : Primitive.coerce_to(group, :long)
    paths.each { |path| Primitive.rb_file_chown(path_of(path), owner, group) }
    paths.size
  end

  # @frozen
  #: (untyped, untyped) -> Integer
  def self.symlink old_name, new_name
    Primitive.rb_file_link(path_of(old_name), path_of(new_name), true)
  end

  # @frozen
  #: (?Integer) -> Integer
  def self.umask *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    mask = args.empty? ? nil : Primitive.coerce_to(args[0], :long)
    Primitive.rb_file_umask(mask)
  end

  # @frozen
  #: (untyped) -> bool
  def self.directory?(file)
    file = path_of(file) unless file.is_a?(IO)
    mode = Primitive.rb_file_stat_mode(file, true)
    return false if mode.nil?
    (mode & Stat::S_IFMT) == Stat::S_IFDIR
  end

  # @frozen
  #: (untyped) -> String
  def self.readlink link
    Primitive.rb_file_readlink(path_of(link))
  end

  # @frozen
  #: (untyped) -> bool
  def self.symlink? file
    mode = Primitive.rb_file_stat_mode(path_of(file), false)
    return false if mode.nil?
    (mode & Stat::S_IFMT) == Stat::S_IFLNK
  end

  # @frozen
  #: (untyped) -> bool
  def self.socket? file
    file = path_of(file) unless file.is_a?(IO)
    mode = Primitive.rb_file_stat_mode(file, true)
    return false if mode.nil?
    (mode & Stat::S_IFMT) == Stat::S_IFSOCK
  end

  # @frozen
  #: () -> String?
  def path
    @path&.dup
  end

  alias to_path path

  # @frozen
  #: () -> Integer
  def size
    Primitive.rb_file_size(self)
  end

  # @frozen
  #: () -> Time
  def atime; stat.atime; end

  # @frozen
  #: () -> Time
  def mtime; stat.mtime; end

  # @frozen
  #: () -> Time
  def ctime; stat.ctime; end

  # @frozen
  #: () -> Time
  def birthtime; stat.birthtime; end

  class Stat
    include Comparable

    S_IFMT = 0o170000
    S_IFREG = 0o100000
    S_IFDIR = 0o040000
    S_IFLNK = 0o120000
    S_IFCHR = 0o020000
    S_IFBLK = 0o060000
    S_IFIFO = 0o010000
    S_IFSOCK = 0o140000
    S_IXUGO = 0o111

    # @frozen
    #: (String | IO) -> void
    def initialize path
      path = File.path(path) unless path.is_a?(IO)
      load Primitive.rb_file_stat(path, true)
    end

    # `attr_reader` leaves no `def` for the annotation scanner to attach to, so the
    # field readers declare their types here.
    #
    # @rbs!
    #   def dev: () -> Integer
    #   def ino: () -> Integer
    #   def mode: () -> Integer
    #   def nlink: () -> Integer
    #   def uid: () -> Integer
    #   def gid: () -> Integer
    #   def rdev: () -> Integer
    #   def size: () -> Integer
    #   def blksize: () -> Integer
    #   def blocks: () -> Integer
    #   def atime_sec: () -> Integer
    #   def atime_nsec: () -> Integer
    #   def mtime_sec: () -> Integer
    #   def mtime_nsec: () -> Integer
    #   def ctime_sec: () -> Integer
    #   def ctime_nsec: () -> Integer
    #   def birthtime_sec: () -> Integer?
    #   def birthtime_nsec: () -> Integer?
    attr_reader :dev, :ino, :mode, :nlink, :uid, :gid, :rdev
    attr_reader :size, :blksize, :blocks

    # `rb_file_ftype`: the type bits of `mode`, named.
    # @frozen
    #: () -> String
    def ftype
      case @mode & S_IFMT
      when S_IFREG then "file"
      when S_IFDIR then "directory"
      when S_IFLNK then "link"
      when S_IFCHR then "characterSpecial"
      when S_IFBLK then "blockSpecial"
      when S_IFIFO then "fifo"
      when S_IFSOCK then "socket"
      else "unknown"
      end
    end

    # The `S_IS*` macros `file.c` tests, with no string in the way.
    # @frozen
    #: () -> bool
    def file?; (@mode & S_IFMT) == S_IFREG; end
    #: () -> bool
    def directory?; (@mode & S_IFMT) == S_IFDIR; end
    #: () -> bool
    def symlink?; (@mode & S_IFMT) == S_IFLNK; end
    #: () -> bool
    def chardev?; (@mode & S_IFMT) == S_IFCHR; end
    #: () -> bool
    def blockdev?; (@mode & S_IFMT) == S_IFBLK; end
    #: () -> bool
    def pipe?; (@mode & S_IFMT) == S_IFIFO; end
    #: () -> bool
    def socket?; (@mode & S_IFMT) == S_IFSOCK; end

    # @frozen
    #: () -> bool
    def setuid?; (@mode & 0o4000) > 0; end
    #: () -> bool
    def setgid?; (@mode & 0o2000) > 0; end
    #: () -> bool
    def sticky?; (@mode & 0o1000) > 0; end

    # @frozen
    #: () -> bool
    def zero?; @size == 0; end

    # nil for an empty file, so `if stat.size?` skips one.
    # @frozen
    #: () -> Integer?
    def size?; @size == 0 ? nil : @size; end

    # @frozen
    #: () -> bool
    def owned?; @uid == Primitive.rb_process_ids[1]; end
    #: () -> bool
    def grpowned?; Primitive.rb_group_member(@gid); end

    # @frozen
    #: () -> bool
    def readable?; permitted?(euid, true, 0o400, 0o40, 0o4); end
    #: () -> bool
    def readable_real?; permitted?(uid_real, true, 0o400, 0o40, 0o4); end
    #: () -> bool
    def writable?; permitted?(euid, true, 0o200, 0o20, 0o2); end
    #: () -> bool
    def writable_real?; permitted?(uid_real, true, 0o200, 0o20, 0o2); end
    #: () -> bool
    def executable?; permitted?(euid, any_x?, 0o100, 0o10, 0o1); end
    #: () -> bool
    def executable_real?; permitted?(uid_real, any_x?, 0o100, 0o10, 0o1); end

    # The permission bits, but only when everyone can read — nil otherwise.
    # @frozen
    #: () -> Integer?
    def world_readable?; (@mode & 0o4) == 0o4 ? @mode & 0o777 : nil; end
    #: () -> Integer?
    def world_writable?; (@mode & 0o2) == 0o2 ? @mode & 0o777 : nil; end

    #: (untyped) -> Integer?
    def <=>(other)
      return nil unless other.is_a?(Stat)
      a = @mtime_sec
      b = other.mtime_sec
      return -1 if a < b
      return 1 if a > b
      an = @mtime_nsec
      bn = other.mtime_nsec
      return -1 if an < bn
      return 1 if an > bn
      0
    end

    attr_reader :atime_sec, :atime_nsec, :mtime_sec, :mtime_nsec
    attr_reader :ctime_sec, :ctime_nsec, :birthtime_sec, :birthtime_nsec

    # @frozen
    #: () -> Time
    def atime; time_at @atime_sec, @atime_nsec; end
    #: () -> Time
    def mtime; time_at @mtime_sec, @mtime_nsec; end
    #: () -> Time
    def ctime; time_at @ctime_sec, @ctime_nsec; end

    # @frozen
    #: () -> Time
    def birthtime
      raise NotImplementedError, "birthtime is unimplemented" if @birthtime_sec.nil?
      time_at @birthtime_sec, @birthtime_nsec
    end

    # @frozen
    #: () -> Integer
    def dev_major; Primitive.rb_dev_split(@dev)[0]; end
    #: () -> Integer
    def dev_minor; Primitive.rb_dev_split(@dev)[1]; end
    #: () -> Integer
    def rdev_major; Primitive.rb_dev_split(@rdev)[0]; end
    #: () -> Integer
    def rdev_minor; Primitive.rb_dev_split(@rdev)[1]; end

    # @frozen
    #: () -> String
    def inspect
      s = "#<#{self.class} " +
        "dev=0x" + @dev.to_s(16) +
        ", ino=" + @ino.to_s +
        ", mode=" + sprintf("%07o", @mode) +
        ", nlink=" + @nlink.to_s +
        ", uid=" + @uid.to_s +
        ", gid=" + @gid.to_s +
        ", rdev=0x" + @rdev.to_s(16) +
        ", size=" + @size.to_s +
        ", blksize=" + @blksize.inspect +
        ", blocks=" + @blocks.inspect +
        ", atime=" + atime.inspect +
        ", mtime=" + mtime.inspect +
        ", ctime=" + ctime.inspect
      # Linux gets birthtime from statx, but inspect shows it only where struct stat has one
      s << ", birthtime=" + birthtime.inspect unless @birthtime_sec.nil? || RUBY_PLATFORM.include?("linux")
      s << ">"
    end

    private

    # @frozen
    #: (Array[Integer?]) -> void
    def load raw
      @dev = raw[0]
      @ino = raw[1]
      @mode = raw[2]
      @nlink = raw[3]
      @uid = raw[4]
      @gid = raw[5]
      @rdev = raw[6]
      @size = raw[7]
      @blksize = raw[8]
      @blocks = raw[9]
      @atime_sec = raw[10]
      @atime_nsec = raw[11]
      @mtime_sec = raw[12]
      @mtime_nsec = raw[13]
      @ctime_sec = raw[14]
      @ctime_nsec = raw[15]
      @birthtime_sec = raw[16]
      @birthtime_nsec = raw[17]
    end

    # @frozen
    #: (Integer, bool, Integer, Integer, Integer) -> bool
    def permitted?(uid, root, user, group, other)
      return root if uid == 0
      return (@mode & user) > 0 if @uid == uid
      return (@mode & group) > 0 if grpowned?
      (@mode & other) > 0
    end

    # @frozen
    #: () -> bool
    def any_x?; (@mode & S_IXUGO) > 0; end
    #: () -> Integer
    def euid; Primitive.rb_process_ids[1]; end
    #: () -> Integer
    def uid_real; Primitive.rb_process_ids[0]; end

    # @frozen
    #: (Integer, Integer) -> Time
    def time_at sec, nsec
      t = Time.allocate
      Primitive.send(t, :epoch_ns=, sec * 1_000_000_000 + nsec)
      t
    end
  end
end

class IO
  IO.include File::Constants
end

module Kernel
  # @frozen
  #: (String | Integer, untyped, ?untyped) -> untyped
  def test cmd, file1, file2 = (no_file2 = true; nil)
    c = if cmd.is_a?(Integer)
      (cmd & 0xff).chr
    else
      s = Primitive.coerce_to(cmd, :str)
      raise ArgumentError, "empty string" if s.empty?
      s[0]
    end

    if c == "=" || c == "<" || c == ">" || c == "-"
      raise ArgumentError, "wrong number of arguments (given 2, expected 3)" if no_file2
      case c
      when "=" then File.mtime(file1) == File.mtime(file2)
      when "<" then File.mtime(file1) < File.mtime(file2)
      when ">" then File.mtime(file1) > File.mtime(file2)
      when "-"
        s1 = File.stat(file1)
        s2 = File.stat(file2)
        s1.dev == s2.dev && s1.ino == s2.ino
      end
    else
      raise ArgumentError, "wrong number of arguments (given 3, expected 2)" unless no_file2
      case c
      when "r" then File.readable?(file1)
      when "R" then File.readable_real?(file1)
      when "w" then File.writable?(file1)
      when "W" then File.writable_real?(file1)
      when "x" then File.executable?(file1)
      when "X" then File.executable_real?(file1)
      when "f" then File.file?(file1)
      when "d" then File.directory?(file1)
      when "e" then File.exist?(file1)
      when "l" then File.symlink?(file1)
      when "p" then File.pipe?(file1)
      when "S" then File.socket?(file1)
      when "b" then File.blockdev?(file1)
      when "c" then File.chardev?(file1)
      when "u" then File.setuid?(file1)
      when "g" then File.setgid?(file1)
      when "k" then File.sticky?(file1)
      when "z" then File.zero?(file1)
      when "s" then File.size?(file1)
      when "o" then File.owned?(file1)
      when "O" then File.stat(file1).uid == Process.uid
      when "G" then File.grpowned?(file1)
      when "A" then File.atime(file1)
      when "C" then File.ctime(file1)
      when "M" then File.mtime(file1)
      else raise ArgumentError, "unknown command ?#{c}"
      end
    end
  end

  module_function :test
end
