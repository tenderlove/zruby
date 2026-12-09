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
  #: (String, Integer, ?String?) -> Integer
  def send mesg, flags, dest_sockaddr = nil
    Primitive.rb_socket_send self, mesg, flags, dest_sockaddr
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
  #: (String) -> Integer
  def bind sockaddr
    Primitive.rb_socket_bind self, sockaddr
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
  #: (String) -> Integer
  def connect sockaddr
    Primitive.rb_socket_connect self, sockaddr
  end

  # @frozen
  #: (String, ?exception: bool) -> (Integer | Symbol)
  def connect_nonblock sockaddr, exception: true
    Primitive.rb_socket_connect_nonblock self, sockaddr, exception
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
  # @frozen
  #: (String | nil, String | Integer | nil, ?Integer?, ?Integer?, ?Integer?, ?Integer?) -> Array[Addrinfo]
  def self.getaddrinfo nodename, service, family = nil, socktype = nil, protocol = nil, flags = nil
    Primitive.rb_socket_getaddrinfo(self, nodename, service, family, socktype, protocol, flags).map do |entry|
      new(entry[3], entry[0], entry[1], entry[2])
    end
  end

  # @frozen
  #: (String, String | Integer) -> Addrinfo
  def self.tcp ip, port
    getaddrinfo(ip, port, Socket::AF_UNSPEC, Socket::SOCK_STREAM, 0, 0).first
  end

  # @frozen
  #: (String, String | Integer) -> Addrinfo
  def self.udp ip, port
    getaddrinfo(ip, port, Socket::AF_UNSPEC, Socket::SOCK_DGRAM, 0, 0).first
  end

  # @frozen
  #: (String, ?Integer) -> Addrinfo
  def self.unix path, socktype = Socket::SOCK_STREAM
    new(Socket.pack_sockaddr_un(path), Socket::AF_UNIX, socktype, 0)
  end

  # @frozen
  #: (String, ?Integer, ?Integer, ?Integer) -> void
  def initialize sockaddr, family = Socket::AF_UNSPEC, socktype = 0, protocol = 0
    @sockaddr = sockaddr
    @afamily = family
    @socktype = socktype
    @protocol = protocol
  end

  # @frozen
  #: () -> Integer
  def afamily
    @afamily
  end
  alias pfamily afamily

  # @frozen
  #: () -> Integer
  def socktype
    @socktype
  end

  # @frozen
  #: () -> Integer
  def protocol
    @protocol
  end

  # @frozen
  #: () -> String
  def to_sockaddr
    @sockaddr
  end

  # @frozen
  #: () -> bool
  def ipv4?
    @afamily == Socket::AF_INET
  end

  # @frozen
  #: () -> bool
  def ipv6?
    @afamily == Socket::AF_INET6
  end

  # @frozen
  #: () -> bool
  def ip?
    ipv4? || ipv6?
  end

  # @frozen
  #: () -> bool
  def unix?
    @afamily == Socket::AF_UNIX
  end

  # @frozen
  #: () -> [String, Integer]
  def ip_unpack
    port, host = Socket.unpack_sockaddr_in(@sockaddr)
    [host, port]
  end

  # @frozen
  #: () -> String
  def ip_address
    ip_unpack[0]
  end

  # @frozen
  #: () -> Integer
  def ip_port
    ip_unpack[1]
  end

  # @frozen
  #: () -> String
  def unix_path
    Socket.unpack_sockaddr_un(@sockaddr)
  end

  # @frozen
  #: () ?{ (Socket) -> untyped } -> untyped
  def connect
    sock = Socket.new(@afamily, @socktype, @protocol)
    begin
      sock.connect(@sockaddr)
      return sock unless block_given?
      yield sock
    ensure
      sock.close if block_given? && !sock.closed?
    end
  end

  # @frozen
  #: () ?{ (Socket) -> untyped } -> untyped
  def bind
    sock = Socket.new(@afamily, @socktype, @protocol)
    begin
      sock.bind(@sockaddr)
      return sock unless block_given?
      yield sock
    ensure
      sock.close if block_given? && !sock.closed?
    end
  end

  # @frozen
  #: (?Integer) ?{ (Socket) -> untyped } -> untyped
  def listen backlog = 5
    sock = Socket.new(@afamily, @socktype, @protocol)
    begin
      sock.bind(@sockaddr)
      sock.listen(backlog)
      return sock unless block_given?
      yield sock
    ensure
      sock.close if block_given? && !sock.closed?
    end
  end

  # @frozen
  #: () -> String
  def inspect
    if unix?
      "#<Addrinfo: #{unix_path}>"
    elsif ip?
      addr = ipv6? ? "[#{ip_address}]:#{ip_port}" : "#{ip_address}:#{ip_port}"
      "#<Addrinfo: #{addr}>"
    else
      "#<Addrinfo: family=#{@afamily}>"
    end
  end
end
