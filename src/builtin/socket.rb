# frozen_string_literal: true

class SocketError < StandardError
end

class BasicSocket < IO
  @@do_not_reverse_lookup = true

  # @frozen
  #: () -> bool
  def self.do_not_reverse_lookup
    @@do_not_reverse_lookup
  end

  # @frozen
  #: (bool) -> bool
  def self.do_not_reverse_lookup= val
    @@do_not_reverse_lookup = !!val
  end

  # @frozen
  #: (Integer) -> BasicSocket
  def self.for_fd fd
    init_socket(Primitive.rb_socket_for_fd(self, fd))
  end

  # @frozen
  #: (*untyped, **untyped) ?{ (BasicSocket) -> untyped } -> untyped
  def self.open *args, **kwargs
    sock = kwargs.empty? ? new(*args) : new(*args, **kwargs)
    return sock unless block_given?
    begin
      yield sock
    ensure
      sock.close unless sock.closed?
    end
  end

  class << self
    private

    # @frozen
    #: (BasicSocket) -> BasicSocket
    def init_socket sock
      sock.do_not_reverse_lookup = BasicSocket.do_not_reverse_lookup
      sock
    end

    # A Linux abstract-namespace name starts with a NUL, so it skips the path checks.
    # Copied first, so a String subclass can't answer `empty?` or `getbyte` itself.
    # @frozen
    #: (untyped) -> String
    def unix_path path
      if Primitive.rb_builtin_is_string(path) && RUBY_PLATFORM.include?("linux")
        str = String.new(path)
        return str if str.empty? || str.getbyte(0) == 0
      end
      File.path(path)
    end

    # @frozen
    #: (untyped) -> Integer
    def coerce_domain domain
      Socket.__send__(:const_get, :ConstLookup).family_arg(domain)
    end

    # @frozen
    #: (untyped) -> Integer
    def coerce_socktype socktype
      Socket.__send__(:const_get, :ConstLookup).socktype_arg(socktype)
    end
  end

  # @frozen
  #: () -> bool
  def sync
    sync = Primitive.rb_getiv(self, :sync)
    sync.nil? ? true : sync
  end

  # @frozen
  #: () -> bool
  def do_not_reverse_lookup
    val = Primitive.rb_getiv(self, :do_not_reverse_lookup)
    val.nil? ? BasicSocket.do_not_reverse_lookup : val
  end

  # @frozen
  #: (bool) -> bool
  def do_not_reverse_lookup= val
    Primitive.rb_setiv(self, :do_not_reverse_lookup, !!val)
  end

  # @frozen
  #: (?(Symbol | String | Integer)) -> Integer
  def shutdown how = :RDWR
    code = if Primitive.rb_builtin_is_fixnum(how)
      unless how == Socket::SHUT_RD || how == Socket::SHUT_WR || how == Socket::SHUT_RDWR
        raise ArgumentError, "argument should be 0, 1, or 2"
      end
      how
    elsif Symbol === how || Primitive.rb_builtin_is_string(how) || Primitive.rb_respond_to(how, :to_str)
      name = Symbol === how ? how.to_s : Primitive.coerce_to(how, :str)
      case name
      when "RD", "SHUT_RD" then Socket::SHUT_RD
      when "WR", "SHUT_WR" then Socket::SHUT_WR
      when "RDWR", "SHUT_RDWR" then Socket::SHUT_RDWR
      else
        raise SocketError, "unknown shutdown argument: #{name}"
      end
    else
      v = Primitive.coerce_to(how, :int)
      unless v == Socket::SHUT_RD || v == Socket::SHUT_WR || v == Socket::SHUT_RDWR
        raise ArgumentError, "argument should be 0, 1, or 2"
      end
      v
    end
    Primitive.rb_socket_shutdown self, code
  end

  # @frozen
  #: () -> nil
  def close_read
    raise IOError, "closed stream" if closed?
    super
  end

  # @frozen
  #: () -> nil
  def close_write
    raise IOError, "closed stream" if closed?
    super
  end

  # @frozen
  #: (Integer, ?Integer, ?String?) -> String?
  def recv maxlen, flags = 0, outbuf = nil
    Primitive.rb_socket_recv self, maxlen, flags, 0, outbuf
  end

  # @frozen
  #: (Integer, ?Integer, ?String?, ?exception: bool) -> (String | Symbol | nil)
  def recv_nonblock maxlen, flags = 0, outbuf = nil, exception: true
    Primitive.rb_socket_recv_nonblock self, maxlen, flags, 0, outbuf, exception
  end

  # @frozen
  #: (untyped, Integer, ?(String | Addrinfo)?) -> Integer
  def send mesg, flags, dest_sockaddr = nil
    m = Primitive.coerce_to(mesg, :str)
    fl = Primitive.coerce_to(flags, :int)
    dest = if dest_sockaddr.nil?
      nil
    elsif Addrinfo === dest_sockaddr
      dest_sockaddr.to_sockaddr
    else
      Primitive.coerce_to(dest_sockaddr, :str)
    end
    Primitive.rb_socket_send self, m, fl, dest
  end

  # @frozen
  #: (untyped, ?Integer, ?(String | Addrinfo)?, *untyped) -> Integer
  def sendmsg mesg, flags = 0, dest_sockaddr = nil, *controls
    sendmsg_internal(mesg, flags, dest_sockaddr, controls, true, true)
  end

  # @frozen
  #: (untyped, ?Integer, ?(String | Addrinfo)?, *untyped, ?exception: bool) -> (Integer | Symbol)
  def sendmsg_nonblock mesg, flags = 0, dest_sockaddr = nil, *controls, exception: true
    sendmsg_internal(mesg, flags, dest_sockaddr, controls, false, exception)
  end

  # @frozen
  #: (?Integer?, ?Integer, ?Integer?, ?scm_rights: bool) -> Array[untyped]?
  def recvmsg maxmesglen = nil, flags = 0, maxcontrollen = nil, scm_rights: false
    recvmsg_internal(maxmesglen, flags, maxcontrollen, scm_rights, true, true)
  end

  # @frozen
  #: (?Integer?, ?Integer, ?Integer?, ?scm_rights: bool, ?exception: bool) -> (Array[untyped] | Symbol | nil)
  def recvmsg_nonblock maxmesglen = nil, flags = 0, maxcontrollen = nil, scm_rights: false, exception: true
    recvmsg_internal(maxmesglen, flags, maxcontrollen, scm_rights, false, exception)
  end

  # @frozen
  #: () -> String
  def getsockname
    Primitive.rb_socket_sockname self, false
  end

  # @frozen
  #: () -> String
  def getpeername
    Primitive.rb_socket_sockname self, true
  end

  # @frozen
  #: () -> Addrinfo
  def local_address
    sa = getsockname
    af = Primitive.rb_socket_sockaddr_info(sa)[0]
    socktype = getsockopt(Socket::SOL_SOCKET, Socket::SO_TYPE).int
    Addrinfo.new(sa, af, socktype, 0)
  end

  # @frozen
  #: () -> Addrinfo
  def remote_address
    sa = getpeername
    af = Primitive.rb_socket_sockaddr_info(sa)[0]
    socktype = getsockopt(Socket::SOL_SOCKET, Socket::SO_TYPE).int
    Addrinfo.new(sa, af, socktype, 0)
  end

  # @frozen
  #: () -> Addrinfo
  def connect_address
    addr = local_address
    afamily = addr.afamily
    if afamily == Socket::AF_INET
      raise SocketError, "unbound IPv4 socket" if addr.ip_port == 0
      if addr.ip_address == "0.0.0.0"
        addr = Addrinfo.new(["AF_INET", addr.ip_port, nil, "127.0.0.1"], addr.pfamily, addr.socktype, addr.protocol)
      end
    elsif defined?(Socket::AF_INET6) && afamily == Socket::AF_INET6
      raise SocketError, "unbound IPv6 socket" if addr.ip_port == 0
      ip = addr.ip_address
      if ip == "::" || ip == "0.0.0.0" || ip == "::ffff:0.0.0.0"
        addr = Addrinfo.new(["AF_INET6", addr.ip_port, nil, "::1"], addr.pfamily, addr.socktype, addr.protocol)
      end
    elsif defined?(Socket::AF_UNIX) && afamily == Socket::AF_UNIX
      raise SocketError, "unbound Unix socket" if addr.unix_path == ""
    end
    addr
  end

  # @frozen
  #: (*untyped) -> Integer
  def setsockopt *args
    if args.size == 1
      opt = args[0]
      level = opt.level
      optname = opt.optname
      optval = opt.data
    elsif args.size == 3
      level, optname, optval = args
    else
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 3)"
    end

    family = Primitive.rb_socket_family self
    lookup = Socket.__send__(:const_get, :ConstLookup)
    lev = lookup.level_arg(family, level)
    opt = lookup.optname_arg(family, lev, optname)
    val = if Primitive.rb_builtin_is_fixnum(optval) || optval == true || optval == false
      optval
    else
      Primitive.coerce_to(optval, :str)
    end
    Primitive.rb_socket_setsockopt self, lev, opt, val
  end

  # @frozen
  #: (untyped, untyped) -> Socket::Option
  def getsockopt level, optname
    family = Primitive.rb_socket_family self
    lookup = Socket.__send__(:const_get, :ConstLookup)
    lev = lookup.level_arg(family, level)
    opt = lookup.optname_arg(family, lev, optname)
    data = Primitive.rb_socket_getsockopt self, lev, opt
    Socket::Option.new(family, lev, opt, data)
  end

  private

  # @frozen
  #: (untyped, Integer, untyped, Array[untyped], bool, bool) -> (Integer | Symbol)
  def sendmsg_internal mesg, flags, dest_sockaddr, controls, blocking, exception
    m = Primitive.coerce_to(mesg, :str)
    fl = Primitive.coerce_to(flags, :int)
    dest = if dest_sockaddr.nil?
      nil
    elsif Addrinfo === dest_sockaddr
      dest_sockaddr.to_sockaddr
    else
      Primitive.coerce_to(dest_sockaddr, :str)
    end

    ctls = if controls.empty?
      nil
    else
      family = Primitive.rb_socket_family self
      lookup = Socket.__send__(:const_get, :ConstLookup)
      controls.map do |c|
        if Socket::AncillaryData === c
          [c.level, c.type, c.data]
        elsif Array === c && c.size == 3
          lev = lookup.level_arg(family, c[0])
          typ = lookup.cmsg_type_arg(family, lev, c[1])
          dat = Primitive.coerce_to(c[2], :str)
          [lev, typ, dat]
        else
          raise TypeError, "expected Socket::AncillaryData or 3-element Array"
        end
      end
    end
    Primitive.rb_socket_sendmsg self, m, fl, dest, ctls, blocking, exception
  end

  # @frozen
  #: (Integer?, Integer, Integer?, bool, bool, bool) -> (Array[untyped] | Symbol | nil)
  def recvmsg_internal maxmesglen, flags, maxcontrollen, scm_rights, blocking, exception
    dlen = maxmesglen.nil? ? nil : Primitive.coerce_to(maxmesglen, :int)
    fl = Primitive.coerce_to(flags, :int)
    clen = maxcontrollen.nil? ? nil : Primitive.coerce_to(maxcontrollen, :int)

    res = Primitive.rb_socket_recvmsg self, dlen, fl, clen, scm_rights, blocking, exception
    return res if res.nil? || res == :wait_readable

    data, sa, rflags, raw_ctls = res
    af = Primitive.rb_socket_sockaddr_info(sa)[0]
    socktype = getsockopt(Socket::SOL_SOCKET, Socket::SO_TYPE).int
    sender_ai = Addrinfo.new(sa, af, socktype, 0)

    out = [data, sender_ai, rflags]
    unless raw_ctls.empty?
      family = Primitive.rb_socket_family self
      raw_ctls.each do |entry|
        lev, typ, cdata, fds = entry
        anc = Socket::AncillaryData.new(family, lev, typ, cdata)
        if fds
          ios = fds.map { |fd| IO.for_fd(fd) }
          anc.__send__(:set_unix_rights, ios)
        end
        out << anc
      end
    end
    out
  end
end

class IPSocket < BasicSocket
  # @frozen
  #: (untyped) -> String
  def self.getaddress host
    Socket.getaddrinfo(host, nil, nil, nil, nil, 0, false)[0][3]
  end

  # @frozen
  #: () -> String
  def inspect
    return super if closed?
    begin
      af, port, _, ip = addr(false)
      "#<#{self.class}:fd #{fileno}, #{af}, #{ip}, #{port}>"
    rescue SystemCallError, IOError, SocketError
      super
    end
  end

  # @frozen
  #: (?(bool | Symbol)?) -> [String, Integer, String, String]
  def addr reverse_lookup = nil
    norev = Socket.__send__(:const_get, :ConstLookup).norevlookup_arg(reverse_lookup, do_not_reverse_lookup)
    Primitive.rb_socket_addr self, false, !norev
  end

  # @frozen
  #: (?(bool | Symbol)?) -> [String, Integer, String, String]
  def peeraddr reverse_lookup = nil
    norev = Socket.__send__(:const_get, :ConstLookup).norevlookup_arg(reverse_lookup, do_not_reverse_lookup)
    Primitive.rb_socket_addr self, true, !norev
  end

  # @frozen
  #: (Integer, ?Integer) -> [String, [String, Integer, String, String]]?
  def recvfrom maxlen, flags = 0
    mode = do_not_reverse_lookup ? 1 : 3
    Primitive.rb_socket_recv self, maxlen, flags, mode, nil
  end

  # @frozen
  #: (Integer, ?Integer, ?String?, ?exception: bool) -> ([String, [String, Integer, String, String]] | Symbol | nil)
  def recvfrom_nonblock maxlen, flags = 0, outbuf = nil, exception: true
    mode = do_not_reverse_lookup ? 1 : 3
    Primitive.rb_socket_recv_nonblock self, maxlen, flags, mode, outbuf, exception
  end
end

class TCPSocket < IPSocket
  # @frozen
  #: (untyped, untyped, ?untyped, ?untyped, ?connect_timeout: Numeric?, ?resolv_timeout: Numeric?, ?open_timeout: Numeric?, ?fast_fallback: bool) -> TCPSocket
  def self.new remote_host, remote_port, local_host = nil, local_port = nil, connect_timeout: nil, resolv_timeout: nil, open_timeout: nil, fast_fallback: Socket.tcp_fast_fallback
    warn "warning: #{self}::new() does not take block; use #{self}::open() instead" if block_given?
    if open_timeout && (connect_timeout || resolv_timeout)
      raise ArgumentError, "Cannot specify open_timeout along with connect_timeout or resolv_timeout"
    end
    lookup = Socket.__send__(:const_get, :ConstLookup)
    rh = lookup.coerce_host(remote_host)
    rp = lookup.coerce_service(remote_port)
    lh = lookup.coerce_host(local_host)
    lp = lookup.coerce_service(local_port)

    if connect_timeout.nil? && resolv_timeout.nil? && open_timeout.nil?
      return init_socket(Primitive.rb_socket_tcp_connect(self, rh, rp, lh, lp))
    end

    local_addr_list = nil
    if !lh.nil? || !lp.nil?
      local_addr_list = Addrinfo.getaddrinfo(lh, lp, nil, :STREAM)
    end

    starts_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    last_error = nil
    Addrinfo.foreach(rh, rp, nil, :STREAM) do |ai|
      local_addr = nil
      if local_addr_list
        local_addr = local_addr_list.find { |lai| lai.afamily == ai.afamily }
        next unless local_addr
      end
      sock = Primitive.rb_socket_create(self, ai.pfamily, ai.socktype, ai.protocol)
      begin
        Primitive.rb_socket_bind(sock, local_addr.to_sockaddr) if local_addr
        timeout = if open_timeout
          t = open_timeout - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - starts_at)
          t < 0 ? 0 : t
        else
          connect_timeout
        end
        loop do
          res = Primitive.rb_socket_connect_nonblock(sock, ai.to_sockaddr, false)
          break if res == 0
          if res == :wait_writable
            unless sock.wait_writable(timeout)
              raise IO::TimeoutError, "user specified timeout for #{ai.ip_address}:#{ai.ip_port}"
            end
            err = sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int
            unless err == 0
              raise SystemCallError.new("connect(2) for #{ai.ip_address}:#{ai.ip_port}", err)
            end
            break
          end
        end
        return init_socket(sock)
      rescue SystemCallError => e
        sock.close unless sock.closed?
        last_error = e
      rescue Exception
        sock.close unless sock.closed?
        raise
      end
    end
    raise last_error if last_error
    raise SocketError, "no appropriate local address"
  end
end

class TCPServer < TCPSocket
  # @frozen
  #: (?untyped, untyped) -> TCPServer
  def self.new hostname = nil, port
    warn "warning: #{self}::new() does not take block; use #{self}::open() instead" if block_given?
    lookup = Socket.__send__(:const_get, :ConstLookup)
    h = lookup.coerce_host(hostname)
    p = lookup.coerce_service(port)
    init_socket(Primitive.rb_socket_tcp_server(self, h, p))
  end

  # @frozen
  #: () -> TCPSocket
  def accept
    BasicSocket.__send__(:init_socket, Primitive.rb_socket_accept(self, TCPSocket, 0))
  end

  # @frozen
  #: (?exception: bool) -> (TCPSocket | Symbol)
  def accept_nonblock exception: true
    res = Primitive.rb_socket_accept_nonblock self, TCPSocket, 0, exception
    return res if res == :wait_readable
    BasicSocket.__send__(:init_socket, res)
  end

  # @frozen
  #: () -> Integer
  def sysaccept
    Primitive.rb_socket_accept self, TCPSocket, 3
  end

  # @frozen
  #: (Integer) -> Integer
  def listen backlog
    Primitive.rb_socket_listen self, backlog
  end
end

class UDPSocket < IPSocket
  # @frozen
  #: (?(Integer | Symbol | String)) -> UDPSocket
  def self.new address_family = Socket::AF_INET
    warn "warning: #{self}::new() does not take block; use #{self}::open() instead" if block_given?
    init_socket(Primitive.rb_socket_create(self, coerce_domain(address_family), Socket::SOCK_DGRAM, 0))
  end

  # @frozen
  #: (untyped, untyped) -> Integer
  def bind host, port
    lookup = Socket.__send__(:const_get, :ConstLookup)
    Primitive.rb_socket_udp_bind self, lookup.coerce_host(host), lookup.coerce_service(port)
  end

  # @frozen
  #: (untyped, untyped) -> Integer
  def connect host, port
    lookup = Socket.__send__(:const_get, :ConstLookup)
    Primitive.rb_socket_udp_connect self, lookup.coerce_host(host), lookup.coerce_service(port)
  end

  # @frozen
  #: (untyped, Integer, *untyped) -> Integer
  def send mesg, flags, *args
    case args.size
    when 0
      super(mesg, flags)
    when 1
      super(mesg, flags, args[0])
    when 2
      lookup = Socket.__send__(:const_get, :ConstLookup)
      m = Primitive.coerce_to(mesg, :str)
      fl = Primitive.coerce_to(flags, :int)
      Primitive.rb_socket_udp_send self, m, fl, lookup.coerce_host(args[0]), lookup.coerce_service(args[1])
    else
      raise ArgumentError, "wrong number of arguments (given #{args.size + 2}, expected 2..4)"
    end
  end
end

class UNIXSocket < BasicSocket
  # @frozen
  #: (untyped) -> UNIXSocket
  def self.new path
    warn "warning: #{self}::new() does not take block; use #{self}::open() instead" if block_given?
    init_socket(Primitive.rb_socket_unix_connect(self, unix_path(path)))
  end

  # @frozen
  #: (?(Integer | Symbol | String), ?Integer?) -> [UNIXSocket, UNIXSocket]
  def self.pair type = Socket::SOCK_STREAM, protocol = 0
    protocol = protocol.nil? ? 0 : Primitive.coerce_to(protocol, :int)
    pair = Primitive.rb_socket_pair self, Socket::AF_UNIX, coerce_socktype(type), protocol
    init_socket(pair[0])
    init_socket(pair[1])
    pair
  end

  class << self
    alias socketpair pair
  end

  # @frozen
  #: () -> [String, String]
  def addr
    Primitive.rb_socket_unix_addr self, false
  end

  # @frozen
  #: () -> [String, String]
  def peeraddr
    Primitive.rb_socket_unix_addr self, true
  end

  # @frozen
  #: () -> String
  def path
    addr[1]
  end

  # @frozen
  #: () -> [Integer, Integer]
  def getpeereid
    Primitive.rb_socket_getpeereid self
  end

  # @frozen
  #: (Integer, ?Integer, ?String?) -> [String, [String, String]]?
  def recvfrom maxlen, flags = 0, outbuf = nil
    res = Primitive.rb_socket_recv self, maxlen, flags, 2, outbuf
    return nil if res.nil?
    sa = res[1]
    path = if sa.nil? || sa.empty?
      ""
    else
      Primitive.rb_socket_sockaddr_info(sa)[2] || ""
    end
    [res[0], ["AF_UNIX", path]]
  end

  # @frozen
  #: ((IO | Integer)) -> nil
  def send_io io
    fd = Primitive.rb_builtin_is_fixnum(io) ? io : io.fileno
    anc = Socket::AncillaryData.int(Socket::AF_UNIX, Socket::SOL_SOCKET, Socket::SCM_RIGHTS, fd)
    sendmsg("\0", 0, nil, anc)
    nil
  end

  # @frozen
  #: (?Class?, ?(Integer | String)?) -> (IO | Integer)
  def recv_io klass = IO, mode = nil
    res = recvmsg(1, 0, nil, scm_rights: true)
    raise SocketError, "file descriptor was not passed" if res.nil?
    _, _, _, *controls = res
    anc = controls.find { |c| c.cmsg_is?(:SOCKET, :RIGHTS) }
    rights = anc ? anc.unix_rights : nil
    raise SocketError, "file descriptor was not passed" if rights.nil? || rights.empty?

    io = rights[0]
    i = 1
    while i < rights.size
      rights[i].close unless rights[i].closed?
      i += 1
    end

    if klass.nil?
      fd = io.fileno
      io.autoclose = false
      fd
    elsif klass == IO && mode.nil?
      io
    else
      fd = io.fileno
      io.autoclose = false
      mode.nil? ? klass.for_fd(fd) : klass.for_fd(fd, mode)
    end
  end
end

class UNIXServer < UNIXSocket
  # @frozen
  #: (untyped) -> UNIXServer
  def self.new path
    warn "warning: #{self}::new() does not take block; use #{self}::open() instead" if block_given?
    init_socket(Primitive.rb_socket_unix_server(self, unix_path(path)))
  end

  # @frozen
  #: () -> UNIXSocket
  def accept
    BasicSocket.__send__(:init_socket, Primitive.rb_socket_accept(self, UNIXSocket, 0))
  end

  # @frozen
  #: (?exception: bool) -> (UNIXSocket | Symbol)
  def accept_nonblock exception: true
    res = Primitive.rb_socket_accept_nonblock self, UNIXSocket, 0, exception
    return res if res == :wait_readable
    BasicSocket.__send__(:init_socket, res)
  end

  # @frozen
  #: () -> Integer
  def sysaccept
    Primitive.rb_socket_accept self, UNIXSocket, 3
  end

  # @frozen
  #: (Integer) -> Integer
  def listen backlog
    Primitive.rb_socket_listen self, backlog
  end
end

class Socket < BasicSocket
  module Constants
    Primitive.rb_socket_constants self
  end

  include Constants

  module ConstLookup
    # @frozen
    #: (String) -> Integer?
    def self.const_value name
      return nil unless /\A[A-Z][A-Za-z0-9_]*\z/.match?(name)
      return nil unless Socket::Constants.const_defined?(name, false)
      Socket::Constants.const_get(name, false)
    end

    # @frozen
    #: (untyped) -> String?
    def self.to_name val
      if val.is_a?(Symbol)
        val.to_s
      elsif Primitive.rb_builtin_is_string(val)
        val
      elsif Primitive.rb_respond_to(val, :to_str)
        Primitive.coerce_to(val, :str)
      else
        nil
      end
    end

    # @frozen
    #: (Integer) -> bool
    def self.ip_family? family
      family == Socket::AF_INET || family == Socket::AF_INET6
    end

    # @frozen
    #: (untyped) -> Integer
    def self.family_arg domain
      return domain if Primitive.rb_builtin_is_fixnum(domain)
      name = to_name(domain)
      return Primitive.coerce_to(domain, :int) unless name

      val = if name.start_with?("AF_") || name.start_with?("PF_")
        const_value(name)
      else
        const_value("AF_#{name}")
      end
      return val unless val.nil?
      raise SocketError, "unknown socket domain: #{name}"
    end

    # @frozen
    #: (untyped) -> Integer
    def self.socktype_arg socktype
      return socktype if Primitive.rb_builtin_is_fixnum(socktype)
      name = to_name(socktype)
      return Primitive.coerce_to(socktype, :int) unless name

      val = name.start_with?("SOCK_") ? const_value(name) : const_value("SOCK_#{name}")
      return val unless val.nil?
      raise SocketError, "unknown socket type: #{name}"
    end

    # @frozen
    #: (Integer, untyped) -> Integer
    def self.level_arg family, level
      return level if Primitive.rb_builtin_is_fixnum(level)
      name = to_name(level)
      return Primitive.coerce_to(level, :int) unless name

      return Socket::SOL_SOCKET if name == "SOCKET" || name == "SOL_SOCKET"

      if ip_family?(family)
        val = if name.start_with?("IPPROTO_") || name.start_with?("SOL_")
          const_value(name)
        else
          const_value("IPPROTO_#{name}") || const_value("SOL_#{name}")
        end
        return val unless val.nil?
      end
      raise SocketError, "unknown protocol level: #{name}"
    end

    # @frozen
    #: (Integer, Integer, untyped) -> Integer
    def self.optname_arg family, level, optname
      return optname if Primitive.rb_builtin_is_fixnum(optname)
      prefix, errmsg = if level == Socket::SOL_SOCKET
        ["SO_", "unknown socket level option name"]
      elsif ip_family?(family)
        case level
        when Socket::IPPROTO_IP then ["IP_", "unknown IP level option name"]
        when Socket::IPPROTO_IPV6 then ["IPV6_", "unknown IPv6 level option name"]
        when Socket::IPPROTO_TCP then ["TCP_", "unknown TCP level option name"]
        when Socket::IPPROTO_UDP then ["UDP_", "unknown UDP level option name"]
        else [nil, nil]
        end
      else
        [nil, nil]
      end

      return Primitive.coerce_to(optname, :int) unless prefix

      name = to_name(optname)
      return Primitive.coerce_to(optname, :int) unless name

      val = name.start_with?(prefix) ? const_value(name) : const_value("#{prefix}#{name}")
      return val unless val.nil?
      raise SocketError, "#{errmsg}: #{name}"
    end

    # @frozen
    #: (String, Integer) -> String?
    def self.find_const_name prefix, value
      Socket::Constants.constants(false).each do |sym|
        s = sym.to_s
        next unless s.start_with?(prefix)
        return s.delete_prefix(prefix) if Socket::Constants.const_get(sym, false) == value
      end
      nil
    end

    # @frozen
    #: (Integer) -> String?
    def self.family_name family
      case family
      when Socket::AF_UNSPEC then "UNSPEC"
      when Socket::AF_UNIX then "UNIX"
      when Socket::AF_INET then "INET"
      when Socket::AF_INET6 then "INET6"
      else find_const_name("AF_", family)
      end
    end

    # @frozen
    #: (Integer) -> String?
    def self.ip_level_name level
      case level
      when Socket::IPPROTO_IP then "IP"
      when Socket::IPPROTO_IPV6 then "IPV6"
      when Socket::IPPROTO_TCP then "TCP"
      when Socket::IPPROTO_UDP then "UDP"
      else find_const_name("IPPROTO_", level)
      end
    end

    # @frozen
    #: (Integer, Integer) -> String?
    def self.optname_name level, optname
      case level
      when Socket::SOL_SOCKET then find_const_name("SO_", optname)
      when Socket::IPPROTO_IP then find_const_name("IP_", optname)
      when Socket::IPPROTO_IPV6 then find_const_name("IPV6_", optname)
      when Socket::IPPROTO_TCP then find_const_name("TCP_", optname)
      when Socket::IPPROTO_UDP then find_const_name("UDP_", optname)
      else nil
      end
    end

    # @frozen
    #: (Integer) -> String?
    def self.afamily_name family
      name = family_name(family)
      name ? "AF_#{name}" : nil
    end

    # @frozen
    #: (Integer) -> String?
    def self.pfamily_name family
      case family
      when Socket::PF_UNSPEC then "PF_UNSPEC"
      when Socket::PF_UNIX then "PF_UNIX"
      when Socket::PF_INET then "PF_INET"
      when Socket::PF_INET6 then "PF_INET6"
      else
        name = find_const_name("PF_", family)
        name ? "PF_#{name}" : nil
      end
    end

    # @frozen
    #: (Integer) -> String?
    def self.ipproto_name proto
      case proto
      when Socket::IPPROTO_IP then "IPPROTO_IP"
      when Socket::IPPROTO_TCP then "IPPROTO_TCP"
      when Socket::IPPROTO_UDP then "IPPROTO_UDP"
      when Socket::IPPROTO_IPV6 then "IPPROTO_IPV6"
      when Socket::IPPROTO_ICMP then "IPPROTO_ICMP"
      when Socket::IPPROTO_ICMPV6 then "IPPROTO_ICMPV6"
      when Socket::IPPROTO_RAW then "IPPROTO_RAW"
      else
        name = find_const_name("IPPROTO_", proto)
        name ? "IPPROTO_#{name}" : nil
      end
    end

    # @frozen
    #: (String) -> Integer?
    def self.ipproto_value name
      if name.start_with?("IPPROTO_")
        const_value(name)
      else
        const_value("IPPROTO_#{name}")
      end
    end

    # @frozen
    #: (Integer) -> String?
    def self.socktype_name socktype
      case socktype
      when Socket::SOCK_STREAM then "SOCK_STREAM"
      when Socket::SOCK_DGRAM then "SOCK_DGRAM"
      else
        name = find_const_name("SOCK_", socktype)
        name ? "SOCK_#{name}" : nil
      end
    end

    # @frozen
    #: (untyped, bool) -> bool
    def self.norevlookup_arg revlookup, default_val
      case revlookup
      when nil then default_val
      when true, :hostname then false
      when false, :numeric then true
      when Symbol
        raise ArgumentError, "invalid reverse_lookup flag: #{revlookup.inspect}"
      else
        raise TypeError, "wrong argument type #{revlookup.class} (expected Symbol)"
      end
    end

    # @frozen
    #: (untyped) -> (String | Integer | nil)
    def self.coerce_host host
      return host if host.nil? || Primitive.rb_builtin_is_fixnum(host) || Primitive.rb_builtin_is_string(host)
      Primitive.coerce_to(host, :str)
    end

    # @frozen
    #: (untyped) -> (String | Integer | nil)
    def self.coerce_service service
      return service if service.nil? || Primitive.rb_builtin_is_fixnum(service) || Primitive.rb_builtin_is_string(service)
      Primitive.coerce_to(service, :str)
    end

    # @frozen
    #: (Integer, Integer, untyped) -> Integer
    def self.cmsg_type_arg family, level, ctype
      return ctype if Primitive.rb_builtin_is_fixnum(ctype)
      prefix, errmsg = if level == Socket::SOL_SOCKET
        ["SCM_", "unknown socket level control message type"]
      elsif ip_family?(family)
        case level
        when Socket::IPPROTO_IP then ["IP_", "unknown IP level control message type"]
        when Socket::IPPROTO_IPV6 then ["IPV6_", "unknown IPv6 level control message type"]
        when Socket::IPPROTO_TCP then ["TCP_", "unknown TCP level control message type"]
        when Socket::IPPROTO_UDP then ["UDP_", "unknown UDP level control message type"]
        else [nil, nil]
        end
      else
        [nil, nil]
      end

      return Primitive.coerce_to(ctype, :int) unless prefix

      name = to_name(ctype)
      return Primitive.coerce_to(ctype, :int) unless name

      val = name.start_with?(prefix) ? const_value(name) : const_value("#{prefix}#{name}")
      return val unless val.nil?
      raise SocketError, "#{errmsg}: #{name}"
    end

    # @frozen
    #: (Integer, Integer) -> String?
    def self.cmsg_type_name level, ctype
      if level == Socket::SOL_SOCKET
        find_const_name("SCM_", ctype)
      else
        optname_name(level, ctype)
      end
    end
  end
  private_constant :ConstLookup

  class AncillaryData
    INT_SIZE = [0].pack("i").bytesize
    private_constant :INT_SIZE

    # @frozen
    #: (untyped, untyped, untyped, untyped) -> void
    def initialize family, cmsg_level, cmsg_type, cmsg_data
      lookup = Socket.__send__(:const_get, :ConstLookup)
      @family = lookup.family_arg(family)
      @level = lookup.level_arg(@family, cmsg_level)
      @type = lookup.cmsg_type_arg(@family, @level, cmsg_type)
      @data = Primitive.coerce_to(cmsg_data, :str)
      @unix_rights = nil
    end

    # @frozen
    #: () -> Integer
    def family
      @family
    end

    # @frozen
    #: () -> Integer
    def level
      @level
    end

    # @frozen
    #: () -> Integer
    def type
      @type
    end

    # @frozen
    #: () -> String
    def data
      @data
    end

    # @frozen
    #: (untyped, untyped) -> bool
    def cmsg_is? cmsg_level, cmsg_type
      lookup = Socket.__send__(:const_get, :ConstLookup)
      lev = lookup.level_arg(@family, cmsg_level)
      typ = lookup.cmsg_type_arg(@family, lev, cmsg_type)
      @level == lev && @type == typ
    end

    # @frozen
    #: (untyped, untyped, untyped, untyped) -> Socket::AncillaryData
    def self.int family, cmsg_level, cmsg_type, integer
      v = Primitive.coerce_to(integer, :int)
      new(family, cmsg_level, cmsg_type, [v].pack("i"))
    end

    # @frozen
    #: () -> Integer
    def int
      if @data.bytesize != INT_SIZE
        raise TypeError, "size differ.  expected as sizeof(int)=#{INT_SIZE} but #{@data.bytesize}"
      end
      @data.unpack1("i")
    end

    # @frozen
    #: (*IO) -> Socket::AncillaryData
    def self.unix_rights *ios
      coerced = ios.map do |io|
        if IO === io
          io
        elsif Primitive.rb_respond_to(io, :to_io)
          res = io.to_io
          raise TypeError, "can't convert #{io.class} to IO" unless IO === res
          res
        else
          raise TypeError, "no implicit conversion of #{io.class} into IO"
        end
      end
      fds = coerced.map(&:fileno).pack("i*")
      anc = new(Socket::AF_UNIX, Socket::SOL_SOCKET, Socket::SCM_RIGHTS, fds)
      anc.__send__(:set_unix_rights, coerced)
      anc
    end

    # @frozen
    #: () -> Array[IO]?
    def unix_rights
      unless @level == Socket::SOL_SOCKET && @type == Socket::SCM_RIGHTS
        raise TypeError, "socket control message expected"
      end
      @unix_rights
    end

    # @frozen
    #: ((Addrinfo | String), untyped, ?(Addrinfo | String)?) -> Socket::AncillaryData
    def self.ip_pktinfo addr, ifindex, spec_dst = nil
      a = Addrinfo === addr ? addr : Addrinfo.ip(addr)
      raise ArgumentError, "IPv4 address expected" unless a.ipv4?
      sd = spec_dst.nil? ? a : (Addrinfo === spec_dst ? spec_dst : Addrinfo.ip(spec_dst))
      raise ArgumentError, "IPv4 address expected" unless sd.ipv4?
      idx = Primitive.coerce_to(ifindex, :int)
      a_bytes = Primitive.rb_socket_sockaddr_info(a.to_sockaddr)[2]
      sd_bytes = Primitive.rb_socket_sockaddr_info(sd.to_sockaddr)[2]
      new(Socket::AF_INET, Socket::IPPROTO_IP, Socket::IP_PKTINFO, [idx].pack("I") + sd_bytes + a_bytes)
    end

    # @frozen
    #: () -> [Addrinfo, Integer, Addrinfo]
    def ip_pktinfo
      unless @level == Socket::IPPROTO_IP && @type == Socket::IP_PKTINFO
        raise TypeError, "IP_PKTINFO expected"
      end
      if @data.bytesize != 12
        raise TypeError, "size differ.  expected as sizeof(struct in_pktinfo)=12 but #{@data.bytesize}"
      end
      idx = @data.byteslice(0, 4).unpack1("I")
      sd_ip = "#{@data.getbyte(4)}.#{@data.getbyte(5)}.#{@data.getbyte(6)}.#{@data.getbyte(7)}"
      a_ip = "#{@data.getbyte(8)}.#{@data.getbyte(9)}.#{@data.getbyte(10)}.#{@data.getbyte(11)}"
      [
        Addrinfo.new(Socket.pack_sockaddr_in(0, a_ip), Socket::PF_INET, 0, 0),
        idx,
        Addrinfo.new(Socket.pack_sockaddr_in(0, sd_ip), Socket::PF_INET, 0, 0),
      ]
    end

    # @frozen
    #: ((Addrinfo | String), untyped) -> Socket::AncillaryData
    def self.ipv6_pktinfo addr, ifindex
      a = Addrinfo === addr ? addr : Addrinfo.ip(addr)
      raise ArgumentError, "IPv6 address expected" unless a.ipv6?
      idx = Primitive.coerce_to(ifindex, :int)
      a_bytes = Primitive.rb_socket_sockaddr_info(a.to_sockaddr)[2]
      new(Socket::AF_INET6, Socket::IPPROTO_IPV6, Socket::IPV6_PKTINFO, a_bytes + [idx].pack("I"))
    end

    # @frozen
    #: () -> [Addrinfo, Integer]
    def ipv6_pktinfo
      unless @level == Socket::IPPROTO_IPV6 && @type == Socket::IPV6_PKTINFO
        raise TypeError, "IPV6_PKTINFO expected"
      end
      if @data.bytesize != 20
        raise TypeError, "size differ.  expected as sizeof(struct in6_pktinfo)=20 but #{@data.bytesize}"
      end
      ip6_str = @data.byteslice(0, 16).unpack("n8").map { |w| sprintf("%x", w) }.join(":")
      idx = @data.byteslice(16, 4).unpack1("I")
      [Addrinfo.new(Socket.pack_sockaddr_in(0, ip6_str), Socket::PF_INET6, 0, 0), idx]
    end

    # @frozen
    #: () -> Addrinfo
    def ipv6_pktinfo_addr
      ipv6_pktinfo[0]
    end

    # @frozen
    #: () -> Integer
    def ipv6_pktinfo_ifindex
      ipv6_pktinfo[1]
    end

    # @frozen
    #: () -> String
    def inspect
      lookup = Socket.__send__(:const_get, :ConstLookup)
      fname = lookup.family_name(@family)
      fstr = fname ? fname : "family:#{@family}"
      if @level == Socket::SOL_SOCKET
        lstr = "SOCKET"
        tname = lookup.cmsg_type_name(@level, @type)
        tstr = tname ? tname : "type:#{@type}"
      elsif lookup.ip_family?(@family)
        lname = lookup.ip_level_name(@level)
        lstr = lname ? lname : "level:#{@level}"
        tname = lookup.cmsg_type_name(@level, @type)
        tstr = tname ? tname : "type:#{@type}"
      else
        lstr = "level:#{@level}"
        tstr = "type:#{@type}"
      end
      vstr = if @level == Socket::SOL_SOCKET && @type == Socket::SCM_RIGHTS && (@data.bytesize % INT_SIZE) == 0 && @data.bytesize > 0
        @data.unpack("i*").join(" ")
      else
        @data.dump
      end
      "#<#{self.class}: #{fstr} #{lstr} #{tstr} #{vstr}>"
    end

    private

    # @frozen
    #: (Array[IO]) -> Array[IO]
    def set_unix_rights ios
      @unix_rights = ios
    end
  end

  class ResolutionError < SocketError
    # @frozen
    #: () -> Integer?
    def error_code
      @error_code
    end

    # @frozen
    #: (?String?, ?Integer?) -> void
    def initialize message = nil, error_code = nil
      @error_code = error_code
      super(message)
    end
  end

  class Ifaddr
    # @frozen
    #: (String, Integer, Integer, Addrinfo?, Addrinfo?, Addrinfo?, Addrinfo?) -> void
    def initialize name, ifindex, flags, addr, netmask, broadaddr, dstaddr
      @name = name
      @ifindex = ifindex
      @flags = flags
      @addr = addr
      @netmask = netmask
      @broadaddr = broadaddr
      @dstaddr = dstaddr
    end
    class << self
      private :new
    end

    # @frozen
    #: () -> String
    def name
      @name
    end

    # @frozen
    #: () -> Integer
    def ifindex
      @ifindex
    end

    # @frozen
    #: () -> Integer
    def flags
      @flags
    end

    # @frozen
    #: () -> Addrinfo?
    def addr
      @addr
    end

    # @frozen
    #: () -> Addrinfo?
    def netmask
      @netmask
    end

    # @frozen
    #: () -> Addrinfo?
    def broadaddr
      @broadaddr
    end

    # @frozen
    #: () -> Addrinfo?
    def dstaddr
      @dstaddr
    end

    # @frozen
    #: () -> String
    def inspect
      ret = +"#<#{self.class} #{@name}"
      if @flags != 0
        rem = @flags
        sep = " "
        %w[
          UP BROADCAST DEBUG LOOPBACK POINTOPOINT RUNNING NOARP PROMISC
          NOTRAILERS ALLMULTI SIMPLEX MASTER SLAVE MULTICAST PORTSEL
          AUTOMEDIA DYNAMIC LOWER_UP DORMANT ECHO
        ].each do |fname|
          cname = :"IFF_#{fname}"
          next unless Socket::Constants.const_defined?(cname, false)
          bit = Socket::Constants.const_get(cname, false)
          if (rem & bit) != 0
            ret << sep << fname
            rem &= ~bit
            sep = ","
          end
        end
        ret << sep << sprintf("0x%x", rem) if rem != 0
      end
      ret << " " << @addr.inspect_sockaddr if @addr
      ret << " netmask=" << @netmask.inspect_sockaddr if @netmask
      ret << " broadcast=" << @broadaddr.inspect_sockaddr if @broadaddr
      ret << " dstaddr=" << @dstaddr.inspect_sockaddr if @dstaddr
      ret << ">"
      ret
    end
  end

  class UDPSource
    # @frozen
    #: (Addrinfo, Addrinfo) { (String) -> untyped } -> void
    def initialize remote_address, local_address, &reply_proc
      @remote_address = remote_address
      @local_address = local_address
      @reply_proc = reply_proc
    end

    # @frozen
    #: () -> Addrinfo
    def remote_address
      @remote_address
    end

    # @frozen
    #: () -> Addrinfo
    def local_address
      @local_address
    end

    # @frozen
    #: (String) -> untyped
    def reply msg
      @reply_proc.call(msg)
    end

    # @frozen
    #: () -> String
    def inspect
      "#<#{self.class}: #{@remote_address.inspect_sockaddr} to #{@local_address.inspect_sockaddr}>"
    end
  end

  class Option
    INT_SIZE = [0].pack("i").bytesize
    LINGER_SIZE = [0, 0].pack("ii").bytesize
    private_constant :INT_SIZE, :LINGER_SIZE

    # @frozen
    #: (untyped, untyped, untyped, untyped) -> void
    def initialize family, level, optname, data
      lookup = Socket.__send__(:const_get, :ConstLookup)
      @family = lookup.family_arg(family)
      @level = lookup.level_arg(@family, level)
      @optname = lookup.optname_arg(@family, @level, optname)
      @data = Primitive.coerce_to(data, :str)
    end

    # @frozen
    #: () -> Integer
    def family
      @family
    end

    # @frozen
    #: () -> Integer
    def level
      @level
    end

    # @frozen
    #: () -> Integer
    def optname
      @optname
    end

    # @frozen
    #: () -> String
    def data
      @data
    end
    alias to_s data

    # @frozen
    #: (untyped, untyped, untyped, untyped) -> Socket::Option
    def self.byte family, level, optname, integer
      v = Primitive.coerce_to(integer, :int)
      new(family, level, optname, [v].pack("C"))
    end

    # @frozen
    #: () -> Integer
    def byte
      if @data.bytesize != 1
        raise TypeError, "size differ.  expected as sizeof(char)=1 but #{@data.bytesize}"
      end
      @data.getbyte(0)
    end

    # @frozen
    #: (untyped, untyped, untyped, untyped) -> Socket::Option
    def self.int family, level, optname, integer
      v = Primitive.coerce_to(integer, :int)
      new(family, level, optname, [v].pack("i"))
    end

    # @frozen
    #: () -> Integer
    def int
      if @data.bytesize != INT_SIZE
        raise TypeError, "size differ.  expected as sizeof(int)=#{INT_SIZE} but #{@data.bytesize}"
      end
      @data.unpack1("i")
    end

    # @frozen
    #: (untyped, untyped, untyped, untyped) -> Socket::Option
    def self.bool family, level, optname, bool
      new(family, level, optname, [bool ? 1 : 0].pack("i"))
    end

    # @frozen
    #: () -> bool
    def bool
      len = @data.bytesize
      if len == 1
        @data.getbyte(0) != 0
      elsif len == INT_SIZE
        @data.unpack1("i") != 0
      else
        raise TypeError, "size differ.  expected as sizeof(int)=#{INT_SIZE} but #{len}"
      end
    end

    # @frozen
    #: (untyped, untyped) -> Socket::Option
    def self.linger onoff, secs
      onoff_i = if Primitive.rb_builtin_is_fixnum(onoff)
        onoff
      elsif Primitive.rb_respond_to(onoff, :to_int)
        Primitive.coerce_to(onoff, :int)
      else
        onoff ? 1 : 0
      end
      secs_i = Primitive.coerce_to(secs, :int)
      new(Socket::AF_UNSPEC, Socket::SOL_SOCKET, Socket::SO_LINGER, [onoff_i, secs_i].pack("ii"))
    end

    # @frozen
    #: () -> [(bool | Integer), Integer]
    def linger
      if @level != Socket::SOL_SOCKET || @optname != Socket::SO_LINGER
        raise TypeError, "linger socket option expected"
      end
      if @data.bytesize != LINGER_SIZE
        raise TypeError, "size differ.  expected as sizeof(struct linger)=#{LINGER_SIZE} but #{@data.bytesize}"
      end
      onoff, secs = @data.unpack("ii")
      vonoff = case onoff
               when 0 then false
               when 1 then true
               else onoff
               end
      [vonoff, secs]
    end

    # @frozen
    #: (untyped) -> Socket::Option
    def self.ipv4_multicast_loop integer
      int(Socket::AF_INET, Socket::IPPROTO_IP, Socket::IP_MULTICAST_LOOP, integer)
    end

    # @frozen
    #: () -> Integer
    def ipv4_multicast_loop
      if @family == Socket::AF_INET && @level == Socket::IPPROTO_IP && @optname == Socket::IP_MULTICAST_LOOP
        return int
      end
      raise TypeError, "ipv4_multicast_loop socket option expected"
    end

    # @frozen
    #: (untyped) -> Socket::Option
    def self.ipv4_multicast_ttl integer
      int(Socket::AF_INET, Socket::IPPROTO_IP, Socket::IP_MULTICAST_TTL, integer)
    end

    # @frozen
    #: () -> Integer
    def ipv4_multicast_ttl
      if @family == Socket::AF_INET && @level == Socket::IPPROTO_IP && @optname == Socket::IP_MULTICAST_TTL
        return int
      end
      raise TypeError, "ipv4_multicast_ttl socket option expected"
    end

    # @frozen
    #: (String) -> Array[untyped]
    def unpack template
      @data.unpack(template)
    end

    # @frozen
    #: () -> String
    def inspect
      lookup = Socket.__send__(:const_get, :ConstLookup)
      fname = lookup.family_name(@family)
      fstr = fname ? fname : "family:#{@family}"

      if @level == Socket::SOL_SOCKET
        lstr = "SOCKET"
        oname = lookup.optname_name(@level, @optname)
        ostr = oname ? oname : "optname:#{@optname}"
      elsif lookup.ip_family?(@family)
        lname = lookup.ip_level_name(@level)
        lstr = lname ? lname : "level:#{@level}"
        oname = lookup.optname_name(@level, @optname)
        ostr = oname ? oname : "optname:#{@optname}"
      else
        lstr = "level:#{@level}"
        ostr = "optname:#{@optname}"
      end

      vstr = inspect_value(lookup)
      "#<#{self.class}: #{fstr} #{lstr} #{ostr} #{vstr}>"
    end

    private

    # @frozen
    #: (untyped) -> String
    def inspect_value lookup
      if @level == Socket::SOL_SOCKET
        case @optname
        when Socket::SO_LINGER
          if @data.bytesize == LINGER_SIZE
            onoff, secs = @data.unpack("ii")
            state = case onoff
                    when 0 then "off"
                    when 1 then "on"
                    else "on(#{onoff})"
                    end
            return "#{state} #{secs}sec"
          end
        when Socket::SO_TYPE
          if @data.bytesize == INT_SIZE
            st = @data.unpack1("i")
            return lookup.socktype_name(st) || st.to_s
          end
        when Socket::SO_DEBUG, Socket::SO_ACCEPTCONN, Socket::SO_BROADCAST,
             Socket::SO_REUSEADDR, Socket::SO_KEEPALIVE, Socket::SO_OOBINLINE,
             Socket::SO_SNDBUF, Socket::SO_RCVBUF, Socket::SO_DONTROUTE,
             Socket::SO_RCVLOWAT, Socket::SO_SNDLOWAT
          return @data.unpack1("i").to_s if @data.bytesize == INT_SIZE
        end
      elsif lookup.ip_family?(@family)
        if @level == Socket::IPPROTO_IP &&
           (@optname == Socket::IP_MULTICAST_LOOP || @optname == Socket::IP_MULTICAST_TTL)
          return @data.unpack1("i").to_s if @data.bytesize == INT_SIZE
        elsif @level == Socket::IPPROTO_IPV6 &&
              (@optname == Socket::IPV6_MULTICAST_HOPS ||
               @optname == Socket::IPV6_UNICAST_HOPS ||
               @optname == Socket::IPV6_V6ONLY)
          return @data.unpack1("i").to_s if @data.bytesize == INT_SIZE
        elsif @level == Socket::IPPROTO_IPV6 && @optname == Socket::IPV6_MULTICAST_LOOP
          return @data.unpack1("I").to_s if @data.bytesize == INT_SIZE
        elsif @level == Socket::IPPROTO_TCP && @optname == Socket::TCP_NODELAY
          return @data.unpack1("i").to_s if @data.bytesize == INT_SIZE
        end
      end
      @data.dump
    end
  end

  # @frozen
  #: ((Integer | Symbol | String), (Integer | Symbol | String), ?Integer?) -> Socket
  def self.new domain, socktype, protocol = 0
    warn "warning: #{self}::new() does not take block; use #{self}::open() instead" if block_given?
    protocol = protocol.nil? ? 0 : Primitive.coerce_to(protocol, :int)
    init_socket(Primitive.rb_socket_create(self, coerce_domain(domain), coerce_socktype(socktype), protocol))
  end

  # @frozen
  #: ((Integer | Symbol | String), (Integer | Symbol | String), ?Integer?) -> [Socket, Socket]
  def self.pair domain, type, protocol = 0
    protocol = protocol.nil? ? 0 : Primitive.coerce_to(protocol, :int)
    pair = Primitive.rb_socket_pair self, coerce_domain(domain), coerce_socktype(type), protocol
    init_socket(pair[0])
    init_socket(pair[1])
    pair
  end

  class << self
    alias socketpair pair
  end

  # @frozen
  #: ((Integer | String | nil), (String | Integer | nil)) -> String
  def self.pack_sockaddr_in port, host
    lookup = Socket.__send__(:const_get, :ConstLookup)
    Primitive.rb_socket_pack_sockaddr_in lookup.coerce_service(port), lookup.coerce_host(host)
  end

  class << self
    alias sockaddr_in pack_sockaddr_in
  end

  # @frozen
  #: ((String | Addrinfo)) -> [Integer, String]
  def self.unpack_sockaddr_in sockaddr
    sa = Addrinfo === sockaddr ? sockaddr.to_sockaddr : Primitive.coerce_to(sockaddr, :str)
    Primitive.rb_socket_unpack_sockaddr_in sa
  end

  # @frozen
  #: (String) -> String
  def self.pack_sockaddr_un path
    Primitive.rb_socket_pack_sockaddr_un Primitive.coerce_to(path, :str)
  end

  class << self
    alias sockaddr_un pack_sockaddr_un
  end

  # @frozen
  #: ((String | Addrinfo)) -> String
  def self.unpack_sockaddr_un sockaddr
    sa = Addrinfo === sockaddr ? sockaddr.to_sockaddr : Primitive.coerce_to(sockaddr, :str)
    Primitive.rb_socket_unpack_sockaddr_un sa
  end

  # @frozen
  #: ((String | Addrinfo)) -> Integer
  def bind sockaddr
    sa = Addrinfo === sockaddr ? sockaddr.to_sockaddr : Primitive.coerce_to(sockaddr, :str)
    Primitive.rb_socket_bind self, sa
  end

  # @frozen
  #: (Integer) -> Integer
  def listen backlog
    Primitive.rb_socket_listen self, backlog
  end

  # @frozen
  #: () -> [Socket, Addrinfo]
  def accept
    sock, sa = Primitive.rb_socket_accept self, Socket, 1
    BasicSocket.__send__(:init_socket, sock)
    [sock, wrap_peer_addrinfo(sa)]
  end

  # @frozen
  #: (?exception: bool) -> ([Socket, Addrinfo] | Symbol)
  def accept_nonblock exception: true
    res = Primitive.rb_socket_accept_nonblock self, Socket, 1, exception
    return res if res == :wait_readable
    BasicSocket.__send__(:init_socket, res[0])
    [res[0], wrap_peer_addrinfo(res[1])]
  end

  # @frozen
  #: () -> [Integer, Addrinfo]
  def sysaccept
    fd, sa = Primitive.rb_socket_accept self, Socket, 2
    [fd, wrap_peer_addrinfo(sa)]
  end

  # @frozen
  #: (Integer, ?Integer) -> [String, Addrinfo]?
  def recvfrom maxlen, flags = 0
    res = Primitive.rb_socket_recv self, maxlen, flags, 2, nil
    return nil if res.nil?
    [res[0], wrap_peer_addrinfo(res[1])]
  end

  # @frozen
  #: (Integer, ?Integer, ?String?, ?exception: bool) -> ([String, Addrinfo] | Symbol | nil)
  def recvfrom_nonblock maxlen, flags = 0, outbuf = nil, exception: true
    res = Primitive.rb_socket_recv_nonblock self, maxlen, flags, 2, outbuf, exception
    return res if res.nil? || res == :wait_readable
    [res[0], wrap_peer_addrinfo(res[1])]
  end

  # @frozen
  #: ((String | Addrinfo)) -> Integer
  def connect sockaddr
    sa = Addrinfo === sockaddr ? sockaddr.to_sockaddr : Primitive.coerce_to(sockaddr, :str)
    Primitive.rb_socket_connect(self, sa)
  end

  # @frozen
  #: ((String | Addrinfo), ?exception: bool) -> (Integer | Symbol)
  def connect_nonblock sockaddr, exception: true
    sa = Addrinfo === sockaddr ? sockaddr.to_sockaddr : Primitive.coerce_to(sockaddr, :str)
    Primitive.rb_socket_connect_nonblock self, sa, exception
  end

  # @frozen
  #: () -> nil
  def ipv6only!
    if defined?(Socket::IPV6_V6ONLY)
      setsockopt(Socket::IPPROTO_IPV6, Socket::IPV6_V6ONLY, 1)
    end
    nil
  end

  # @frozen
  #: () -> String
  def self.gethostname
    Primitive.rb_socket_gethostname self
  end

  # Looks up `host`, through the current fiber scheduler if it can and `host` is a name.
  # @frozen
  #: (untyped, String?, String?, Integer?, Integer?, Integer?, Integer?, bool) -> Array
  def self.resolve recv, host, service, family, socktype, protocol, flags, strict
    scheduler = Fiber.current_scheduler
    numeric = Socket::AI_NUMERICHOST
    host = Primitive.coerce_to(host, :str) unless scheduler.nil? || host.nil? || Integer === host
    if scheduler.nil? || host.nil? || Integer === host || host.empty? || (flags || 0) & numeric != 0 || !Primitive.rb_respond_to(scheduler, :address_resolve)
      return Primitive.rb_socket_getaddrinfo(recv, host, service, family, socktype, protocol, flags, strict)
    end
    flags = (flags || 0) | numeric
    begin
      return Primitive.rb_socket_getaddrinfo(recv, host, service, family, socktype, protocol, flags, strict)
    rescue SocketError => e
      not_found = e
    end
    entries = []
    (scheduler.address_resolve(host) || []).each do |address|
      entries.concat(Primitive.rb_socket_getaddrinfo(recv, address, service, family, socktype, protocol, flags, strict))
    rescue SocketError
      # Of another family, say. The others may do.
    end
    raise not_found if entries.empty?
    entries
  end
  private_class_method :resolve

  # @frozen
  #: (untyped, untyped, ?untyped, ?untyped, ?untyped, ?untyped, ?untyped) -> Array[Array[untyped]]
  def self.getaddrinfo host, service, family = nil, socktype = nil, protocol = nil, flags = nil, reverse_lookup = nil
    lookup = Socket.__send__(:const_get, :ConstLookup)
    h = lookup.coerce_host(host)
    s = lookup.coerce_service(service)
    fam = family.nil? ? nil : lookup.family_arg(family)
    stype = socktype.nil? ? nil : lookup.socktype_arg(socktype)
    proto = protocol.nil? ? nil : Primitive.coerce_to(protocol, :int)
    fl = flags.nil? ? nil : Primitive.coerce_to(flags, :int)
    norev = lookup.norevlookup_arg(reverse_lookup, BasicSocket.do_not_reverse_lookup)

    entries = Primitive.send(Socket, :resolve, self, h, s, fam, stype, proto, fl, false)
    entries.map do |entry|
      af, st, pr, sa, canonname = entry
      ip, port_s = Primitive.rb_socket_getnameinfo(sa, Socket::NI_NUMERICHOST | Socket::NI_NUMERICSERV)
      hostname = if canonname
        canonname
      elsif norev
        ip
      else
        begin
          Primitive.rb_socket_getnameinfo(sa, Socket::NI_NUMERICSERV)[0]
        rescue SocketError
          ip
        end
      end
      af_name = lookup.afamily_name(af) || "AF_UNKNOWN"
      [af_name, port_s.to_i, hostname, ip, af, st, pr]
    end
  end

  # @frozen
  #: (untyped, ?Integer?) -> [String, String]
  def self.getnameinfo sockaddr, flags = 0
    fl = flags.nil? ? 0 : Primitive.coerce_to(flags, :int)
    if Addrinfo === sockaddr
      return Primitive.rb_socket_getnameinfo(sockaddr.to_sockaddr, fl)
    elsif Primitive.rb_builtin_is_string(sockaddr) || Primitive.rb_respond_to(sockaddr, :to_str)
      sa = Primitive.coerce_to(sockaddr, :str)
      return Primitive.rb_socket_getnameinfo(sa, fl)
    elsif Array === sockaddr || Primitive.rb_respond_to(sockaddr, :to_ary)
      ary = Array === sockaddr ? sockaddr : sockaddr.to_ary
      if ary.length == 3
        af = ary[0]
        port = ary[1]
        host = ary[2]
        ai_flags = 0
      elsif ary.length >= 4
        af = ary[0]
        port = ary[1]
        if ary[3].nil?
          host = ary[2]
          ai_flags = 0
        else
          host = ary[3]
          ai_flags = Socket::AI_NUMERICHOST
        end
      else
        raise ArgumentError, "array size should be 3 or 4, #{ary.length} given"
      end
      lookup = Socket.__send__(:const_get, :ConstLookup)
      fam = af.nil? ? Socket::PF_UNSPEC : lookup.family_arg(af)
      stype = (fl & Socket::NI_DGRAM) != 0 ? Socket::SOCK_DGRAM : Socket::SOCK_STREAM
      entries = Primitive.send(Socket, :resolve, self, lookup.coerce_host(host), lookup.coerce_service(port), fam, stype, 0, ai_flags, false)
      first = Primitive.rb_socket_getnameinfo(entries[0][3], fl)
      i = 1
      while i < entries.length
        other = Primitive.rb_socket_getnameinfo(entries[i][3], fl)
        if other[0] != first[0] || other[1] != first[1]
          raise SocketError, "sockaddr resolved to multiple nodename"
        end
        i += 1
      end
      first
    else
      raise TypeError, "expecting String or Array"
    end
  end

  # @frozen
  #: (untyped, ?untyped) -> Integer
  def self.getservbyname service, proto = "tcp"
    s = Primitive.coerce_to(service, :str)
    p = proto.nil? ? nil : Primitive.coerce_to(proto, :str)
    Primitive.rb_socket_getservbyname s, p
  end

  # @frozen
  #: (untyped, ?untyped) -> String
  def self.getservbyport port, proto = "tcp"
    pt = Primitive.coerce_to(port, :int)
    p = proto.nil? ? nil : Primitive.coerce_to(proto, :str)
    Primitive.rb_socket_getservbyport pt, p
  end

  # @frozen
  #: () -> Array[Socket::Ifaddr]
  def self.getifaddrs
    Primitive.rb_socket_getifaddrs.map do |entry|
      name, ifindex, flags, addr_sa, netmask_sa, broadaddr_sa, dstaddr_sa = entry
      addr = addr_sa ? wrap_ifaddr_sa(addr_sa) : nil
      netmask = netmask_sa ? wrap_ifaddr_sa(netmask_sa) : nil
      broadaddr = broadaddr_sa ? wrap_ifaddr_sa(broadaddr_sa) : nil
      dstaddr = dstaddr_sa ? wrap_ifaddr_sa(dstaddr_sa) : nil
      Ifaddr.__send__(:new, name, ifindex, flags, addr, netmask, broadaddr, dstaddr)
    end
  end

  # @frozen
  #: () -> Array[Addrinfo]
  def self.ip_address_list
    list = []
    getifaddrs.each do |ifa|
      a = ifa.addr
      list << a if a && a.ip?
    end
    list
  end

  @@tcp_fast_fallback = true

  # @frozen
  #: () -> bool
  def self.tcp_fast_fallback
    @@tcp_fast_fallback
  end

  # @frozen
  #: (bool) -> bool
  def self.tcp_fast_fallback= val
    @@tcp_fast_fallback = !!val
  end

  # @frozen
  #: (untyped, untyped, ?untyped, ?untyped, ?connect_timeout: Numeric?, ?resolv_timeout: Numeric?, ?open_timeout: Numeric?, ?fast_fallback: bool) ?{ (Socket) -> untyped } -> untyped
  def self.tcp host, port, local_host = nil, local_port = nil, connect_timeout: nil, resolv_timeout: nil, open_timeout: nil, fast_fallback: tcp_fast_fallback
    if open_timeout && (connect_timeout || resolv_timeout)
      raise ArgumentError, "Cannot specify open_timeout along with connect_timeout or resolv_timeout"
    end

    last_error = nil
    ret = nil
    local_addr_list = nil
    if !local_host.nil? || !local_port.nil?
      local_addr_list = Addrinfo.getaddrinfo(local_host, local_port, nil, :STREAM, nil, timeout: open_timeout || resolv_timeout)
    end

    starts_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Addrinfo.foreach(host, port, nil, :STREAM, timeout: open_timeout || resolv_timeout) do |ai|
      if local_addr_list
        local_addr = local_addr_list.find { |local_ai| local_ai.afamily == ai.afamily }
        next unless local_addr
      else
        local_addr = nil
      end
      begin
        timeout = if open_timeout
          t = open_timeout - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - starts_at)
          t < 0 ? 0 : t
        else
          connect_timeout
        end
        sock = local_addr ? ai.connect_from(local_addr, timeout: timeout) : ai.connect(timeout: timeout)
      rescue SystemCallError => e
        last_error = e
        next
      end
      ret = sock
      break
    end

    unless ret
      raise last_error if last_error
      raise SocketError, "no appropriate local address"
    end

    if block_given?
      begin
        yield ret
      ensure
        ret.close unless ret.closed?
      end
    else
      ret
    end
  end

  # @frozen
  #: (?String?, (String | Integer)) ?{ (Array[Socket]) -> untyped } -> untyped
  def self.tcp_server_sockets host = nil, port
    if port == 0
      sockets = tcp_server_sockets_port0(host)
    else
      last_error = nil
      sockets = []
      begin
        Addrinfo.foreach(host, port, nil, :STREAM, nil, Socket::AI_PASSIVE) do |ai|
          begin
            s = ai.listen
          rescue SystemCallError => e
            last_error = e
            next
          end
          sockets << s
        end
        raise last_error if sockets.empty?
      rescue Exception
        sockets.each(&:close)
        raise
      end
    end

    if block_given?
      begin
        yield sockets
      ensure
        sockets.each(&:close)
      end
    else
      sockets
    end
  end

  # @frozen
  #: (*(Socket | Array[Socket])) { (Socket, Addrinfo) -> untyped } -> void
  def self.accept_loop *sockets
    sockets.flatten!(1)
    raise ArgumentError, "no sockets" if sockets.empty?
    loop do
      readable, _, _ = IO.select(sockets)
      readable.each do |r|
        res = r.accept_nonblock(exception: false)
        next if res == :wait_readable
        yield res[0], res[1]
      end
    end
  end

  # @frozen
  #: (?String?, (String | Integer)) { (Socket, Addrinfo) -> untyped } -> void
  def self.tcp_server_loop host = nil, port, &b
    tcp_server_sockets(host, port) do |sockets|
      accept_loop(sockets, &b)
    end
  end

  # @frozen
  #: (?String?, (String | Integer)) ?{ (Array[Socket]) -> untyped } -> untyped
  def self.udp_server_sockets host = nil, port
    last_error = nil
    sockets = []

    ipv6_recvpktinfo = if defined?(Socket::IPV6_RECVPKTINFO)
      Socket::IPV6_RECVPKTINFO
    elsif defined?(Socket::IPV6_PKTINFO)
      Socket::IPV6_PKTINFO
    else
      nil
    end

    local_addrs = Socket.ip_address_list

    ip_list = []
    Addrinfo.foreach(host, port, nil, :DGRAM, nil, Socket::AI_PASSIVE) do |ai|
      if ai.ipv4? && ai.ip_address == "0.0.0.0"
        local_addrs.each do |a|
          next unless a.ipv4?
          ip_list << Addrinfo.new(a.to_sockaddr, :INET, :DGRAM, 0)
        end
      elsif ai.ipv6? && ai.ip_address == "::" && !ipv6_recvpktinfo
        local_addrs.each do |a|
          next unless a.ipv6?
          ip_list << Addrinfo.new(a.to_sockaddr, :INET6, :DGRAM, 0)
        end
      else
        ip_list << ai
      end
    end
    ip_list.uniq!(&:to_sockaddr)

    if port == 0
      sockets = ip_sockets_port0(ip_list, false)
    else
      ip_list.each do |ip|
        ai = Addrinfo.udp(ip.ip_address, port)
        begin
          s = ai.bind
        rescue SystemCallError => e
          last_error = e
          next
        end
        sockets << s
      end
      raise last_error if sockets.empty?
    end

    sockets.each do |s|
      ai = s.local_address
      if ipv6_recvpktinfo && ai.ipv6? && ai.ip_address == "::"
        s.setsockopt(:IPV6, ipv6_recvpktinfo, 1)
      end
    end

    if block_given?
      begin
        yield sockets
      ensure
        sockets.each(&:close)
      end
    else
      sockets
    end
  end

  # @frozen
  #: (Array[Socket]) { (String, Socket::UDPSource) -> untyped } -> void
  def self.udp_server_recv sockets
    sockets.each do |r|
      res = r.recvmsg_nonblock(exception: false)
      next if res == :wait_readable || res.nil?
      msg, sender_addrinfo, _, *controls = res
      ai = r.local_address
      pktinfo = ai.ipv6? ? controls.find { |c| c.cmsg_is?(:IPV6, :PKTINFO) } : nil
      if pktinfo
        ai = Addrinfo.udp(pktinfo.ipv6_pktinfo_addr.ip_address, ai.ip_port)
        yield msg, UDPSource.new(sender_addrinfo, ai) { |reply_msg|
          r.sendmsg(reply_msg, 0, sender_addrinfo, pktinfo)
        }
      else
        yield msg, UDPSource.new(sender_addrinfo, ai) { |reply_msg|
          r.send(reply_msg, 0, sender_addrinfo)
        }
      end
    end
  end

  # @frozen
  #: (Array[Socket]) { (String, Socket::UDPSource) -> untyped } -> void
  def self.udp_server_loop_on sockets, &b
    loop do
      readable, _, _ = IO.select(sockets)
      udp_server_recv(readable, &b)
    end
  end

  # @frozen
  #: (?String?, (String | Integer)) { (String, Socket::UDPSource) -> untyped } -> void
  def self.udp_server_loop host = nil, port, &b
    udp_server_sockets(host, port) do |sockets|
      udp_server_loop_on(sockets, &b)
    end
  end

  # @frozen
  #: (String) ?{ (Socket) -> untyped } -> untyped
  def self.unix path
    sock = Addrinfo.unix(path).connect
    if block_given?
      begin
        yield sock
      ensure
        sock.close unless sock.closed?
      end
    else
      sock
    end
  end

  # @frozen
  #: (String) ?{ (Socket) -> untyped } -> untyped
  def self.unix_server_socket path
    unless unix_socket_abstract_name?(path)
      begin
        st = File.lstat(path)
      rescue Errno::ENOENT
      end
      if st && st.socket? && st.owned?
        File.unlink(path)
      end
    end
    s = Addrinfo.unix(path).listen
    if block_given?
      begin
        yield s
      ensure
        s.close unless s.closed?
        File.unlink(path) unless unix_socket_abstract_name?(path)
      end
    else
      s
    end
  end

  # @frozen
  #: (String) { (Socket, Addrinfo) -> untyped } -> void
  def self.unix_server_loop path, &b
    unix_server_socket(path) do |serv|
      accept_loop(serv, &b)
    end
  end

  class << self
    private

    # @frozen
    #: (String) -> Addrinfo
    def wrap_ifaddr_sa sa
      af = Primitive.rb_socket_sockaddr_info(sa)[0]
      Addrinfo.new(sa, af, 0, 0)
    end

    # @frozen
    #: (Array[Addrinfo], bool) -> Array[Socket]
    def ip_sockets_port0 ai_list, reuseaddr
      sockets = []
      begin
        sockets.clear
        port = nil
        ai_list.each do |ai|
          begin
            s = Socket.new(ai.pfamily, ai.socktype, ai.protocol)
          rescue SystemCallError
            next
          end
          sockets << s
          s.ipv6only! if ai.ipv6?
          s.setsockopt(:SOCKET, :REUSEADDR, 1) if reuseaddr
          unless port
            s.bind(ai)
            port = s.local_address.ip_port
          else
            s.bind(ai.family_addrinfo(ai.ip_address, port))
          end
        end
      rescue Errno::EADDRINUSE
        sockets.each(&:close)
        retry
      rescue Exception
        sockets.each(&:close)
        raise
      end
      sockets
    end

    # @frozen
    #: (String?) -> Array[Socket]
    def tcp_server_sockets_port0 host
      ai_list = Addrinfo.getaddrinfo(host, 0, nil, :STREAM, nil, Socket::AI_PASSIVE)
      sockets = ip_sockets_port0(ai_list, true)
      begin
        sockets.each { |s| s.listen(Socket::SOMAXCONN) }
      rescue Exception
        sockets.each(&:close)
        raise
      end
      sockets
    end

    # @frozen
    #: (String) -> bool
    def unix_socket_abstract_name? path
      RUBY_PLATFORM.include?("linux") && (path.empty? || path.start_with?("\0"))
    end
  end

  private

  # @frozen
  #: (String) -> Addrinfo
  def wrap_peer_addrinfo sa
    af = Primitive.rb_socket_sockaddr_info(sa)[0]
    socktype = getsockopt(Socket::SOL_SOCKET, Socket::SO_TYPE).int
    Addrinfo.new(sa, af, socktype, 0)
  end
end

class Addrinfo
  class << self
    private

    # @frozen
    #: (String, Integer, Integer, Integer, String?, String?) -> Addrinfo
    def from_parts sockaddr, pfamily, socktype, protocol, canonname, inspectname
      ai = allocate
      ai.__send__(:init_raw, sockaddr, pfamily, socktype, protocol, canonname, inspectname)
      ai
    end

    # @frozen
    #: (untyped, untyped, String?) -> String?
    def make_inspectname node, service, sockaddr
      if sockaddr
        begin
          h, p = Primitive.rb_socket_getnameinfo(sockaddr, Socket::NI_NUMERICHOST | Socket::NI_NUMERICSERV)
          node = nil if Primitive.rb_builtin_is_string(node) && h == node
          if Primitive.rb_builtin_is_string(service) && p == service
            service = nil
          elsif Primitive.rb_builtin_is_fixnum(service) && p.to_i == service
            service = nil
          end
        rescue SocketError, ArgumentError
        end
      end

      res = Primitive.rb_builtin_is_string(node) ? node.dup : nil
      if Primitive.rb_builtin_is_string(service)
        res = res ? "#{res}:#{service}" : ":#{service}"
      elsif Primitive.rb_builtin_is_fixnum(service) && service != 0
        res = res ? "#{res}:#{service}" : ":#{service}"
      end
      res ? res.freeze : nil
    end
  end

  # @frozen
  #: (untyped, untyped, ?untyped, ?untyped, ?untyped, ?untyped, ?timeout: Numeric?) -> Array[Addrinfo]
  def self.getaddrinfo nodename, service, family = nil, socktype = nil, protocol = nil, flags = nil, timeout: nil
    lookup = Socket.__send__(:const_get, :ConstLookup)
    node = lookup.coerce_host(nodename)
    serv = lookup.coerce_service(service)
    fam = family.nil? ? nil : lookup.family_arg(family)
    stype = socktype.nil? ? nil : lookup.socktype_arg(socktype)
    proto = protocol.nil? ? nil : Primitive.coerce_to(protocol, :int)
    fl = flags.nil? ? nil : Primitive.coerce_to(flags, :int)

    entries = Primitive.send(Socket, :resolve, self, node, serv, fam, stype, proto, fl, false)
    first_sa = entries.empty? ? nil : entries[0][3]
    iname = make_inspectname(node, serv, first_sa)
    entries.map do |entry|
      from_parts(entry[3], entry[0], entry[1], entry[2], entry[4], iname)
    end
  end

  # @frozen
  #: (untyped, untyped, ?untyped, ?untyped, ?untyped, ?untyped, ?timeout: Numeric?) ?{ (Addrinfo) -> untyped } -> untyped
  def self.foreach nodename, service, family = nil, socktype = nil, protocol = nil, flags = nil, timeout: nil, &block
    getaddrinfo(nodename, service, family, socktype, protocol, flags, timeout: timeout).each(&block)
  end

  # @frozen
  #: (untyped) -> Addrinfo
  def self.ip host
    lookup = Socket.__send__(:const_get, :ConstLookup)
    h = lookup.coerce_host(host)
    entries = Primitive.send(Socket, :resolve, self, h, nil, Socket::PF_UNSPEC, 0, 0, 0, false)
    entry = entries[0]
    iname = make_inspectname(h, nil, entry[3])
    from_parts(entry[3], entry[0], 0, 0, entry[4], iname)
  end

  # @frozen
  #: (untyped, untyped) -> Addrinfo
  def self.tcp host, port
    lookup = Socket.__send__(:const_get, :ConstLookup)
    h = lookup.coerce_host(host)
    p = lookup.coerce_service(port)
    entries = Primitive.send(Socket, :resolve, self, h, p, Socket::PF_UNSPEC, Socket::SOCK_STREAM, Socket::IPPROTO_TCP, 0, false)
    entry = entries[0]
    iname = make_inspectname(h, p, entry[3])
    from_parts(entry[3], entry[0], entry[1], entry[2], entry[4], iname)
  end

  # @frozen
  #: (untyped, untyped) -> Addrinfo
  def self.udp host, port
    lookup = Socket.__send__(:const_get, :ConstLookup)
    h = lookup.coerce_host(host)
    p = lookup.coerce_service(port)
    entries = Primitive.send(Socket, :resolve, self, h, p, Socket::PF_UNSPEC, Socket::SOCK_DGRAM, Socket::IPPROTO_UDP, 0, false)
    entry = entries[0]
    iname = make_inspectname(h, p, entry[3])
    from_parts(entry[3], entry[0], entry[1], entry[2], entry[4], iname)
  end

  # @frozen
  #: (untyped, ?untyped) -> Addrinfo
  def self.unix path, socktype = Socket::SOCK_STREAM
    lookup = Socket.__send__(:const_get, :ConstLookup)
    st = socktype.nil? ? Socket::SOCK_STREAM : lookup.socktype_arg(socktype)
    p = Primitive.coerce_to(path, :str)
    from_parts(Socket.pack_sockaddr_un(p), Socket::PF_UNIX, st, 0, nil, nil)
  end

  # @frozen
  #: (untyped, ?untyped, ?untyped, ?untyped) -> void
  def initialize sockaddr, family = nil, socktype = nil, protocol = nil
    raise TypeError, "already initialized socket address" if @sockaddr
    lookup = Socket.__send__(:const_get, :ConstLookup)
    i_pfamily = family.nil? ? Socket::PF_UNSPEC : lookup.family_arg(family)
    i_socktype = socktype.nil? ? 0 : lookup.socktype_arg(socktype)
    i_protocol = protocol.nil? ? 0 : Primitive.coerce_to(protocol, :int)

    ary = if Array === sockaddr
      sockaddr
    elsif Primitive.rb_respond_to(sockaddr, :to_ary)
      sockaddr.to_ary
    else
      nil
    end

    if ary
      af_str = Primitive.coerce_to(ary[0], :str)
      af = lookup.family_arg(af_str)
      if af == Socket::AF_INET || af == Socket::AF_INET6
        service = Primitive.coerce_to(ary[1], :int)
        nodename = ary[2].nil? ? nil : Primitive.coerce_to(ary[2], :str)
        numericnode = Primitive.coerce_to(ary[3], :str)
        pf = i_pfamily != 0 ? i_pfamily : af
        flags = Socket::AI_NUMERICHOST | Socket::AI_NUMERICSERV
        entries = Primitive.send(Socket, :resolve, Addrinfo, numericnode, service, pf, i_socktype, i_protocol, flags, true)
        entry = entries[0]
        iname = (numericnode == nodename) ? nil : Addrinfo.__send__(:make_inspectname, nodename, service, entry[3])
        init_raw(entry[3], pf, i_socktype, i_protocol, entry[4], iname)
      elsif af == Socket::AF_UNIX
        path = Primitive.coerce_to(ary[1], :str)
        init_raw(Socket.pack_sockaddr_un(path), Socket::PF_UNIX, Socket::SOCK_STREAM, 0, nil, nil)
      else
        raise SocketError, "unexpected address family"
      end
    else
      sa = Primitive.coerce_to(sockaddr, :str)
      raise ArgumentError, "sockaddr string too big" if sa.bytesize > 128
      init_raw(sa.b, i_pfamily, i_socktype, i_protocol, nil, nil)
    end
  end

  # @frozen
  #: () -> Integer
  def afamily
    check_initialized
    Primitive.rb_socket_sockaddr_info(@sockaddr)[0]
  end

  # @frozen
  #: () -> Integer
  def pfamily
    check_initialized
    @pfamily
  end

  # @frozen
  #: () -> Integer
  def socktype
    check_initialized
    @socktype
  end

  # @frozen
  #: () -> Integer
  def protocol
    check_initialized
    @protocol
  end

  # @frozen
  #: () -> String?
  def canonname
    check_initialized
    @canonname
  end

  # @frozen
  #: () -> String
  def to_sockaddr
    check_initialized
    @sockaddr.b
  end
  alias to_s to_sockaddr

  # @frozen
  #: () -> bool
  def ipv4?
    afamily == Socket::AF_INET
  end

  # @frozen
  #: () -> bool
  def ipv6?
    afamily == Socket::AF_INET6
  end

  # @frozen
  #: () -> bool
  def ip?
    af = afamily
    af == Socket::AF_INET || af == Socket::AF_INET6
  end

  # @frozen
  #: () -> bool
  def unix?
    afamily == Socket::AF_UNIX
  end

  # @frozen
  #: (?Integer?) -> [String, String]
  def getnameinfo flags = 0
    check_initialized
    fl = flags.nil? ? 0 : Primitive.coerce_to(flags, :int)
    fl |= Socket::NI_DGRAM if @socktype == Socket::SOCK_DGRAM
    if unix?
      return [Socket.gethostname, unix_path]
    end
    Primitive.rb_socket_getnameinfo(@sockaddr, fl)
  end

  # @frozen
  #: () -> [String, Integer]
  def ip_unpack
    raise SocketError, "need IPv4 or IPv6 address" unless ip?
    host, port = getnameinfo(Socket::NI_NUMERICHOST | Socket::NI_NUMERICSERV)
    [host, port.to_i]
  end

  # @frozen
  #: () -> String
  def ip_address
    raise SocketError, "need IPv4 or IPv6 address" unless ip?
    getnameinfo(Socket::NI_NUMERICHOST | Socket::NI_NUMERICSERV)[0]
  end

  # @frozen
  #: () -> Integer
  def ip_port
    check_initialized
    af, port, _, expected_len = Primitive.rb_socket_sockaddr_info(@sockaddr)
    if af == Socket::AF_INET
      raise SocketError, "unexpected sockaddr size for IPv4" if @sockaddr.bytesize != expected_len
      port
    elsif af == Socket::AF_INET6
      raise SocketError, "unexpected sockaddr size for IPv6" if @sockaddr.bytesize != expected_len
      port
    else
      raise SocketError, "need IPv4 or IPv6 address"
    end
  end

  # @frozen
  #: () -> bool
  def ipv4_private?
    b = ipv4_bytes
    return false unless b
    b0 = b.getbyte(0)
    b1 = b.getbyte(1)
    b0 == 10 || (b0 == 172 && (b1 & 0xf0) == 16) || (b0 == 192 && b1 == 168)
  end

  # @frozen
  #: () -> bool
  def ipv4_loopback?
    b = ipv4_bytes
    return false unless b
    b.getbyte(0) == 127
  end

  # @frozen
  #: () -> bool
  def ipv4_multicast?
    b = ipv4_bytes
    return false unless b
    (b.getbyte(0) & 0xf0) == 224
  end

  # @frozen
  #: () -> bool
  def ipv6_unspecified?
    b = ipv6_bytes
    return false unless b
    b == "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00".b
  end

  # @frozen
  #: () -> bool
  def ipv6_loopback?
    b = ipv6_bytes
    return false unless b
    b == "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01".b
  end

  # @frozen
  #: () -> bool
  def ipv6_multicast?
    b = ipv6_bytes
    return false unless b
    b.getbyte(0) == 0xff
  end

  # @frozen
  #: () -> bool
  def ipv6_linklocal?
    b = ipv6_bytes
    return false unless b
    b.getbyte(0) == 0xfe && (b.getbyte(1) & 0xc0) == 0x80
  end

  # @frozen
  #: () -> bool
  def ipv6_sitelocal?
    b = ipv6_bytes
    return false unless b
    b.getbyte(0) == 0xfe && (b.getbyte(1) & 0xc0) == 0xc0
  end

  # @frozen
  #: () -> bool
  def ipv6_unique_local?
    b = ipv6_bytes
    return false unless b
    (b.getbyte(0) & 0xfe) == 0xfc
  end

  # @frozen
  #: () -> bool
  def ipv6_v4mapped?
    b = ipv6_bytes
    return false unless b
    b.byteslice(0, 12) == "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff".b
  end

  # @frozen
  #: () -> bool
  def ipv6_v4compat?
    b = ipv6_bytes
    return false unless b
    return false unless b.byteslice(0, 12) == "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00".b
    !(b.getbyte(12) == 0 && b.getbyte(13) == 0 && b.getbyte(14) == 0 && (b.getbyte(15) == 0 || b.getbyte(15) == 1))
  end

  # @frozen
  #: () -> bool
  def ipv6_mc_nodelocal?
    b = ipv6_bytes
    return false unless b
    b.getbyte(0) == 0xff && (b.getbyte(1) & 0x0f) == 0x01
  end

  # @frozen
  #: () -> bool
  def ipv6_mc_linklocal?
    b = ipv6_bytes
    return false unless b
    b.getbyte(0) == 0xff && (b.getbyte(1) & 0x0f) == 0x02
  end

  # @frozen
  #: () -> bool
  def ipv6_mc_sitelocal?
    b = ipv6_bytes
    return false unless b
    b.getbyte(0) == 0xff && (b.getbyte(1) & 0x0f) == 0x05
  end

  # @frozen
  #: () -> bool
  def ipv6_mc_orglocal?
    b = ipv6_bytes
    return false unless b
    b.getbyte(0) == 0xff && (b.getbyte(1) & 0x0f) == 0x08
  end

  # @frozen
  #: () -> bool
  def ipv6_mc_global?
    b = ipv6_bytes
    return false unless b
    b.getbyte(0) == 0xff && (b.getbyte(1) & 0x0f) == 0x0e
  end

  # @frozen
  #: () -> Addrinfo?
  def ipv6_to_ipv4
    return nil unless ipv6_v4mapped? || ipv6_v4compat?
    b = ipv6_bytes
    ip4 = "#{b.getbyte(12)}.#{b.getbyte(13)}.#{b.getbyte(14)}.#{b.getbyte(15)}"
    sa4 = Socket.pack_sockaddr_in(0, ip4)
    Addrinfo.__send__(:from_parts, sa4, Socket::PF_INET, @socktype, @protocol, @canonname, @inspectname)
  end

  # @frozen
  #: () -> String
  def unix_path
    check_initialized
    af, _, path, _ = Primitive.rb_socket_sockaddr_info(@sockaddr)
    raise SocketError, "need AF_UNIX address" unless af == Socket::AF_UNIX
    raise SocketError, "too short AF_UNIX address" if path.nil?
    path
  end

  # @frozen
  #: () -> String
  def inspect_sockaddr
    check_initialized
    return "empty-sockaddr" if @sockaddr.bytesize == 0
    af, port, data, expected_len = Primitive.rb_socket_sockaddr_info(@sockaddr)
    case af
    when Socket::AF_UNSPEC
      expected_len == 0 && @sockaddr.bytesize < 2 ? "too-short-sockaddr" : "UNSPEC"
    when Socket::AF_INET
      parts = []
      4.times do |i|
        parts << (data && i < data.bytesize ? data.getbyte(i).to_s : "?")
      end
      s = parts.join(".")
      if port.nil?
        s = "#{s}:?"
      elsif port != 0
        s = "#{s}:#{port}"
      end
      if @sockaddr.bytesize != expected_len
        s = "#{s} (#{@sockaddr.bytesize} bytes for #{expected_len} bytes sockaddr_in)"
      end
      s
    when Socket::AF_INET6
      if @sockaddr.bytesize < expected_len
        "too-short-AF_INET6-sockaddr #{@sockaddr.bytesize} bytes"
      else
        host, _ = Primitive.rb_socket_getnameinfo(@sockaddr, Socket::NI_NUMERICHOST | Socket::NI_NUMERICSERV)
        s = port == 0 ? host : "[#{host}]:#{port}"
        if @sockaddr.bytesize > expected_len
          s = "#{s}(sockaddr #{@sockaddr.bytesize - expected_len} bytes too long)"
        end
        s
      end
    when Socket::AF_UNIX
      if data.nil?
        "too-short-AF_UNIX-sockaddr"
      elsif data.empty?
        "empty-path-AF_UNIX-sockaddr"
      else
        printable = true
        data.each_byte do |c|
          if c < 0x21 || c > 0x7e
            printable = false
            break
          end
        end
        if printable
          data.start_with?("/") ? data : "UNIX #{data}"
        else
          hex = data.bytes.map { |c| sprintf(":%02x", c) }.join
          "UNIX#{hex}"
        end
      end
    else
      lookup = Socket.__send__(:const_get, :ConstLookup)
      name = lookup.afamily_name(af)
      name ? "#{name} address format unknown" : "unknown address family #{af}"
    end
  end

  # @frozen
  #: () -> String
  def inspect
    check_initialized
    lookup = Socket.__send__(:const_get, :ConstLookup)
    ret = +"#<#{self.class}: #{inspect_sockaddr}"
    af = afamily
    if @pfamily != 0 && af != @pfamily
      pf = lookup.pfamily_name(@pfamily)
      ret << (pf ? " #{pf}" : " PF_???(#{@pfamily})")
    end

    internet = @pfamily == Socket::PF_INET || @pfamily == Socket::PF_INET6
    if internet && @socktype == Socket::SOCK_STREAM && (@protocol == 0 || @protocol == Socket::IPPROTO_TCP)
      ret << " TCP"
    elsif internet && @socktype == Socket::SOCK_DGRAM && (@protocol == 0 || @protocol == Socket::IPPROTO_UDP)
      ret << " UDP"
    else
      if @socktype != 0
        st = lookup.socktype_name(@socktype)
        ret << (st ? " #{st}" : " SOCK_???(#{@socktype})")
      end
      if @protocol != 0
        pr = internet ? lookup.ipproto_name(@protocol) : nil
        ret << (pr ? " #{pr}" : " UNKNOWN_PROTOCOL(#{@protocol})")
      end
    end

    ret << " #{@canonname}" unless @canonname.nil?
    ret << " (#{@inspectname})" unless @inspectname.nil?
    ret << ">"
    ret
  end

  # @frozen
  #: () -> Array[untyped]
  def marshal_dump
    check_initialized
    lookup = Socket.__send__(:const_get, :ConstLookup)
    af = afamily

    pf = lookup.pfamily_name(@pfamily)
    raise SocketError, "unknown protocol family: #{@pfamily}" unless pf

    st = if @socktype == 0
      0
    else
      name = lookup.socktype_name(@socktype)
      raise SocketError, "unknown socktype: #{@socktype}" unless name
      name
    end

    pr = if @protocol == 0
      0
    elsif lookup.ip_family?(af)
      name = lookup.ipproto_name(@protocol)
      raise SocketError, "unknown IP protocol: #{@protocol}" unless name
      name
    else
      raise SocketError, "unknown protocol: #{@protocol}"
    end

    af_name = lookup.afamily_name(af)
    raise SocketError, "unknown address family: #{af}" unless af_name

    sa = if af == Socket::AF_UNIX
      unix_path
    else
      Primitive.rb_socket_getnameinfo(@sockaddr, Socket::NI_NUMERICHOST | Socket::NI_NUMERICSERV)
    end

    [af_name, sa, pf, st, pr, @canonname, @inspectname]
  end

  # @frozen
  #: (Array[untyped]) -> Addrinfo
  def marshal_load ary
    raise TypeError, "already initialized socket address" if @sockaddr
    ary = ary.to_ary unless Array === ary
    lookup = Socket.__send__(:const_get, :ConstLookup)

    af_str = Primitive.coerce_to(ary[0], :str)
    af = begin
      lookup.family_arg(af_str)
    rescue SocketError
      raise TypeError, "unexpected address family"
    end

    pf_str = Primitive.coerce_to(ary[2], :str)
    pf = begin
      lookup.family_arg(pf_str)
    rescue SocketError
      raise TypeError, "unexpected protocol family"
    end

    st_v = ary[3]
    st = if st_v == 0
      0
    else
      st_str = Primitive.coerce_to(st_v, :str)
      begin
        lookup.socktype_arg(st_str)
      rescue SocketError
        raise TypeError, "unexpected socktype"
      end
    end

    pr_v = ary[4]
    pr = if pr_v == 0
      0
    elsif lookup.ip_family?(af)
      pr_str = Primitive.coerce_to(pr_v, :str)
      val = lookup.ipproto_value(pr_str)
      raise TypeError, "unexpected protocol" if val.nil?
      val
    else
      raise TypeError, "unexpected protocol"
    end

    cname = ary[5].nil? ? nil : Primitive.coerce_to(ary[5], :str)
    iname = ary[6].nil? ? nil : Primitive.coerce_to(ary[6], :str)

    sa_v = ary[1]
    sa = if af == Socket::AF_UNIX
      Socket.pack_sockaddr_un(Primitive.coerce_to(sa_v, :str))
    else
      pair = Array === sa_v ? sa_v : sa_v.to_ary
      flags = Socket::AI_NUMERICHOST | Socket::AI_NUMERICSERV
      entries = Primitive.send(Socket, :resolve, Addrinfo, pair[0], pair[1], pf, st, pr, flags, true)
      entries[0][3]
    end

    init_raw(sa, pf, st, pr, cname, iname)
    self
  end

  # @frozen
  #: (*untyped) -> Addrinfo
  def family_addrinfo *args
    if args.empty?
      raise ArgumentError, "no address specified"
    elsif Addrinfo === args[0]
      raise ArgumentError, "too many arguments" if args.length != 1
      addrinfo = args[0]
      if pfamily != addrinfo.pfamily || socktype != addrinfo.socktype
        raise ArgumentError, "Addrinfo type mismatch"
      end
      addrinfo
    elsif ip?
      raise ArgumentError, "IP address needs host and port but #{args.length} arguments given" if args.length != 2
      host, port = args
      Addrinfo.getaddrinfo(host, port, pfamily, socktype, protocol)[0]
    elsif unix?
      raise ArgumentError, "UNIX socket needs single path argument but #{args.length} arguments given" if args.length != 1
      Addrinfo.unix(args[0])
    else
      raise ArgumentError, "unexpected family"
    end
  end

  # @frozen
  #: (?timeout: Numeric?) ?{ (Socket) -> untyped } -> untyped
  def connect timeout: nil, &block
    connect_internal(nil, timeout, &block)
  end

  # @frozen
  #: (*untyped, ?timeout: Numeric?) ?{ (Socket) -> untyped } -> untyped
  def connect_from *args, timeout: nil, &block
    connect_internal(family_addrinfo(*args), timeout, &block)
  end

  # @frozen
  #: (*untyped, ?timeout: Numeric?) ?{ (Socket) -> untyped } -> untyped
  def connect_to *args, timeout: nil, &block
    remote_addrinfo = family_addrinfo(*args)
    remote_addrinfo.connect_internal(self, timeout, &block)
  end

  # @frozen
  #: () ?{ (Socket) -> untyped } -> untyped
  def bind
    sock = Socket.new(pfamily, socktype, protocol)
    begin
      sock.ipv6only! if ipv6?
      sock.setsockopt(:SOCKET, :REUSEADDR, 1)
      sock.bind(self)
    rescue Exception
      sock.close unless sock.closed?
      raise
    end
    if block_given?
      begin
        yield sock
      ensure
        sock.close unless sock.closed?
      end
    else
      sock
    end
  end

  # @frozen
  #: (?Integer) ?{ (Socket) -> untyped } -> untyped
  def listen backlog = Socket::SOMAXCONN
    sock = Socket.new(pfamily, socktype, protocol)
    begin
      sock.ipv6only! if ipv6?
      sock.setsockopt(:SOCKET, :REUSEADDR, 1) unless pfamily == Socket::PF_UNIX
      sock.bind(self)
      sock.listen(backlog)
    rescue Exception
      sock.close unless sock.closed?
      raise
    end
    if block_given?
      begin
        yield sock
      ensure
        sock.close unless sock.closed?
      end
    else
      sock
    end
  end

  protected

  # @frozen
  #: (Addrinfo?, ?Numeric?) ?{ (Socket) -> untyped } -> untyped
  def connect_internal local_addrinfo, timeout = nil
    sock = Socket.new(pfamily, socktype, protocol)
    begin
      sock.ipv6only! if ipv6?
      sock.bind(local_addrinfo) if local_addrinfo
      if timeout
        loop do
          res = sock.connect_nonblock(self, exception: false)
          break if res == 0
          if res == :wait_writable
            unless sock.wait_writable(timeout)
              raise Errno::ETIMEDOUT, "user specified timeout for #{inspect_sockaddr}"
            end
            err = sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int
            unless err == 0
              raise SystemCallError.new("connect(2) for #{inspect_sockaddr}", err)
            end
            break
          end
        end
      else
        sock.connect(self)
      end
    rescue Exception
      sock.close unless sock.closed?
      raise
    end
    if block_given?
      begin
        yield sock
      ensure
        sock.close unless sock.closed?
      end
    else
      sock
    end
  end

  private

  # @frozen
  #: (String, Integer, Integer, Integer, String?, String?) -> void
  def init_raw sockaddr, pfamily, socktype, protocol, canonname, inspectname
    @sockaddr = sockaddr
    @pfamily = pfamily
    @socktype = socktype
    @protocol = protocol
    @canonname = canonname
    @inspectname = inspectname
  end

  # @frozen
  #: () -> void
  def check_initialized
    raise TypeError, "uninitialized socket address" unless @sockaddr
  end

  # @frozen
  #: () -> String?
  def ipv4_bytes
    check_initialized
    af, _, data, expected_len = Primitive.rb_socket_sockaddr_info(@sockaddr)
    return nil unless af == Socket::AF_INET && @sockaddr.bytesize == expected_len && data && data.bytesize == 4
    data
  end

  # @frozen
  #: () -> String?
  def ipv6_bytes
    check_initialized
    af, _, data, expected_len = Primitive.rb_socket_sockaddr_info(@sockaddr)
    return nil unless af == Socket::AF_INET6 && @sockaddr.bytesize == expected_len && data && data.bytesize == 16
    data
  end
end
