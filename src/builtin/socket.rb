# frozen_string_literal: true

class SocketError < StandardError
end

class BasicSocket < IO
  @do_not_reverse_lookup = true

  # @frozen
  #: () -> bool
  def self.do_not_reverse_lookup
    @do_not_reverse_lookup
  end

  # @frozen
  #: (bool) -> bool
  def self.do_not_reverse_lookup= val
    @do_not_reverse_lookup = !!val
  end

  # @frozen
  #: (Integer) -> BasicSocket
  def self.for_fd fd
    Primitive.rb_socket_for_fd self, fd
  end

  class << self
    private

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
    @sync.nil? ? true : @sync
  end

  # @frozen
  #: () -> bool
  def do_not_reverse_lookup
    if @do_not_reverse_lookup.nil?
      BasicSocket.do_not_reverse_lookup
    else
      @do_not_reverse_lookup
    end
  end

  # @frozen
  #: (bool) -> bool
  def do_not_reverse_lookup= val
    @do_not_reverse_lookup = !!val
  end

  # @frozen
  #: (?(Symbol | String | Integer)) -> Integer
  def shutdown how = :RDWR
    code = case how
           when :RD, :SHUT_RD, "RD", "SHUT_RD", Socket::SHUT_RD
             Socket::SHUT_RD
           when :WR, :SHUT_WR, "WR", "SHUT_WR", Socket::SHUT_WR
             Socket::SHUT_WR
           when :RDWR, :SHUT_RDWR, "RDWR", "SHUT_RDWR", Socket::SHUT_RDWR
             Socket::SHUT_RDWR
           else
             raise ArgumentError, "unknown shutdown argument: #{how.inspect}"
           end
    Primitive.rb_socket_shutdown self, code
  end

  # @frozen
  #: () -> nil
  def close_read
    shutdown Socket::SHUT_RD
    nil
  end

  # @frozen
  #: () -> nil
  def close_write
    shutdown Socket::SHUT_WR
    nil
  end

  # @frozen
  #: (Integer, ?Integer) -> String
  def recv maxlen, flags = 0
    Primitive.rb_socket_recv self, maxlen, flags, false
  end

  # @frozen
  #: (Integer, ?Integer, ?exception: bool) -> (String | Symbol)
  def recv_nonblock maxlen, flags = 0, exception: true
    Primitive.rb_socket_recv_nonblock self, maxlen, flags, false, exception
  end

  # @frozen
  #: (String, Integer, ?(String | Addrinfo)?) -> Integer
  def send mesg, flags, dest_sockaddr = nil
    dest = Addrinfo === dest_sockaddr ? dest_sockaddr.to_sockaddr : dest_sockaddr
    Primitive.rb_socket_send self, mesg, flags, dest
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
end

class IPSocket < BasicSocket
  # @frozen
  #: (?bool?) -> [String, Integer, String, String]
  def addr reverse_lookup = nil
    rev = reverse_lookup.nil? ? !do_not_reverse_lookup : !!reverse_lookup
    Primitive.rb_socket_addr self, false, rev
  end

  # @frozen
  #: (?bool?) -> [String, Integer, String, String]
  def peeraddr reverse_lookup = nil
    rev = reverse_lookup.nil? ? !do_not_reverse_lookup : !!reverse_lookup
    Primitive.rb_socket_addr self, true, rev
  end

  # @frozen
  #: (Integer, ?Integer) -> [String, [String, Integer, String, String]]
  def recvfrom maxlen, flags = 0
    Primitive.rb_socket_recv self, maxlen, flags, true
  end

  # @frozen
  #: (Integer, ?Integer, ?exception: bool) -> ([String, [String, Integer, String, String]] | Symbol)
  def recvfrom_nonblock maxlen, flags = 0, exception: true
    Primitive.rb_socket_recv_nonblock self, maxlen, flags, true, exception
  end
end

class TCPSocket < IPSocket
  # @frozen
  #: (String?, (Integer | String), ?String?, ?(Integer | String)?) -> TCPSocket
  def self.new remote_host, remote_port, local_host = nil, local_port = nil
    Primitive.rb_socket_tcp_connect self, remote_host, remote_port, local_host, local_port
  end

  class << self
    alias open new
  end
end

class TCPServer < TCPSocket
  # @frozen
  #: ((String | Integer | nil), ?(Integer | String)?) -> TCPServer
  def self.new hostname, port = nil
    if port.nil? && (Integer === hostname || hostname.nil?)
      port = hostname
      hostname = nil
    end
    Primitive.rb_socket_tcp_server self, hostname, port
  end

  # @frozen
  #: ((String | Integer | nil), ?(Integer | String)?) -> TCPServer
  #: ((String | Integer | nil), ?(Integer | String)?) { (TCPServer) -> untyped } -> untyped
  def self.open hostname, port = nil
    sock = new(hostname, port)
    return sock unless block_given?
    begin
      yield sock
    ensure
      sock.close unless sock.closed?
    end
  end

  # @frozen
  #: () -> TCPSocket
  def accept
    Primitive.rb_socket_accept self, TCPSocket
  end

  # @frozen
  #: (?exception: bool) -> (TCPSocket | Symbol)
  def accept_nonblock exception: true
    Primitive.rb_socket_accept_nonblock self, TCPSocket, exception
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
    Primitive.rb_socket_create self, coerce_domain(address_family), Socket::SOCK_DGRAM, 0
  end

  class << self
    alias open new
  end

  # @frozen
  #: (String?, (Integer | String)) -> Integer
  def bind host, port
    Primitive.rb_socket_udp_bind self, host, port
  end

  # @frozen
  #: (String?, (Integer | String)) -> Integer
  def connect host, port
    Primitive.rb_socket_udp_connect self, host, port
  end

  # @frozen
  #: (String, Integer, ?String?, ?(Integer | String)?) -> Integer
  def send mesg, flags, host = nil, port = nil
    if host.nil? && port.nil?
      Primitive.rb_socket_send self, mesg, flags, nil
    else
      Primitive.rb_socket_udp_send self, mesg, flags, host, port
    end
  end
end

class UNIXSocket < BasicSocket
  # @frozen
  #: (String) -> UNIXSocket
  def self.new path
    Primitive.rb_socket_unix_connect self, path
  end

  class << self
    alias open new
  end

  # @frozen
  #: (?(Integer | Symbol | String), ?Integer?) -> [UNIXSocket, UNIXSocket]
  def self.pair type = Socket::SOCK_STREAM, protocol = 0
    protocol = protocol.nil? ? 0 : Primitive.coerce_to(protocol, :int)
    Primitive.rb_socket_pair self, Socket::AF_UNIX, coerce_socktype(type), protocol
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
end

class UNIXServer < UNIXSocket
  # @frozen
  #: (String) -> UNIXServer
  def self.new path
    Primitive.rb_socket_unix_server self, path
  end

  class << self
    alias open new
  end

  # @frozen
  #: () -> UNIXSocket
  def accept
    Primitive.rb_socket_accept self, UNIXSocket
  end

  # @frozen
  #: (?exception: bool) -> (UNIXSocket | Symbol)
  def accept_nonblock exception: true
    Primitive.rb_socket_accept_nonblock self, UNIXSocket, exception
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
  end
  private_constant :ConstLookup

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
    protocol = protocol.nil? ? 0 : Primitive.coerce_to(protocol, :int)
    Primitive.rb_socket_create self, coerce_domain(domain), coerce_socktype(socktype), protocol
  end

  class << self
    alias open new
  end

  # @frozen
  #: ((Integer | Symbol | String), (Integer | Symbol | String), ?Integer?) -> [Socket, Socket]
  def self.pair domain, type, protocol = 0
    protocol = protocol.nil? ? 0 : Primitive.coerce_to(protocol, :int)
    Primitive.rb_socket_pair self, coerce_domain(domain), coerce_socktype(type), protocol
  end

  class << self
    alias socketpair pair
  end

  # @frozen
  #: ((Integer | String | nil), String?) -> String
  def self.pack_sockaddr_in port, host
    Primitive.rb_socket_pack_sockaddr_in port, host
  end

  class << self
    alias sockaddr_in pack_sockaddr_in
  end

  # @frozen
  #: (String) -> [Integer, String]
  def self.unpack_sockaddr_in sockaddr
    Primitive.rb_socket_unpack_sockaddr_in sockaddr
  end

  # @frozen
  #: (String) -> String
  def self.pack_sockaddr_un path
    Primitive.rb_socket_pack_sockaddr_un path
  end

  class << self
    alias sockaddr_un pack_sockaddr_un
  end

  # @frozen
  #: (String) -> String
  def self.unpack_sockaddr_un sockaddr
    Primitive.rb_socket_unpack_sockaddr_un sockaddr
  end

  # @frozen
  #: ((String | Addrinfo)) -> Integer
  def bind sockaddr
    sa = Addrinfo === sockaddr ? sockaddr.to_sockaddr : sockaddr
    Primitive.rb_socket_bind self, sa
  end

  # @frozen
  #: (Integer) -> Integer
  def listen backlog
    Primitive.rb_socket_listen self, backlog
  end

  # @frozen
  #: () -> Socket
  def accept
    Primitive.rb_socket_accept self, Socket
  end

  # @frozen
  #: (?exception: bool) -> (Socket | Symbol)
  def accept_nonblock exception: true
    Primitive.rb_socket_accept_nonblock self, Socket, exception
  end

  # @frozen
  #: ((String | Addrinfo)) -> Integer
  def connect sockaddr
    sa = Addrinfo === sockaddr ? sockaddr.to_sockaddr : sockaddr
    Primitive.rb_socket_connect self, sa
  end

  # @frozen
  #: ((String | Addrinfo), ?exception: bool) -> (Integer | Symbol)
  def connect_nonblock sockaddr, exception: true
    sa = Addrinfo === sockaddr ? sockaddr.to_sockaddr : sockaddr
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

  # @frozen
  #: (String | nil, String | Integer) -> Array[Socket]
  def self.tcp_server_sockets host, port
    ais = Addrinfo.getaddrinfo(host, port, nil, SOCK_STREAM, 0, nil)
    sockets = []
    begin
      ais.each do |ai|
        s = new(ai.afamily, ai.socktype, ai.protocol)
        sockets << s
        s.setsockopt(SOL_SOCKET, SO_REUSEADDR, 1)
        s.bind(ai.to_sockaddr)
        s.listen(SOMAXCONN)
      end
    rescue Exception
      sockets.each(&:close)
      raise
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
    fam = family.nil? ? nil : lookup.family_arg(family)
    stype = socktype.nil? ? nil : lookup.socktype_arg(socktype)
    proto = protocol.nil? ? nil : Primitive.coerce_to(protocol, :int)
    fl = flags.nil? ? nil : Primitive.coerce_to(flags, :int)

    entries = Primitive.rb_socket_getaddrinfo(self, nodename, service, fam, stype, proto, fl, false)
    first_sa = entries.empty? ? nil : entries[0][3]
    iname = make_inspectname(nodename, service, first_sa)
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
    entries = Primitive.rb_socket_getaddrinfo(self, host, nil, Socket::PF_UNSPEC, 0, 0, 0, false)
    entry = entries[0]
    iname = make_inspectname(host, nil, entry[3])
    from_parts(entry[3], entry[0], 0, 0, entry[4], iname)
  end

  # @frozen
  #: (untyped, untyped) -> Addrinfo
  def self.tcp host, port
    entries = Primitive.rb_socket_getaddrinfo(self, host, port, Socket::PF_UNSPEC, Socket::SOCK_STREAM, Socket::IPPROTO_TCP, 0, false)
    entry = entries[0]
    iname = make_inspectname(host, port, entry[3])
    from_parts(entry[3], entry[0], entry[1], entry[2], entry[4], iname)
  end

  # @frozen
  #: (untyped, untyped) -> Addrinfo
  def self.udp host, port
    entries = Primitive.rb_socket_getaddrinfo(self, host, port, Socket::PF_UNSPEC, Socket::SOCK_DGRAM, Socket::IPPROTO_UDP, 0, false)
    entry = entries[0]
    iname = make_inspectname(host, port, entry[3])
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
        entries = Primitive.rb_socket_getaddrinfo(Addrinfo, numericnode, service, pf, i_socktype, i_protocol, flags, true)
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
      entries = Primitive.rb_socket_getaddrinfo(Addrinfo, pair[0], pair[1], pf, st, pr, flags, true)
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
              raise Errno::ETIMEDOUT, "user specified timeout for #{ip_address}:#{ip_port}"
            end
            err = sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int
            unless err == 0
              raise SystemCallError.new("connect(2) for #{ip_address}:#{ip_port}", err)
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
