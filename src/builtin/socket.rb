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
    #: (Integer | Symbol | String) -> Integer
    def coerce_domain domain
      return domain if Primitive.rb_builtin_is_fixnum(domain)
      name = if domain.is_a?(Symbol)
        domain.to_s
      elsif Primitive.rb_builtin_is_string(domain)
        domain
      elsif Primitive.rb_respond_to(domain, :to_str)
        Primitive.coerce_to(domain, :str)
      else
        return Primitive.coerce_to(domain, :int)
      end
      case name
      when "UNSPEC", "AF_UNSPEC", "PF_UNSPEC" then Socket::AF_UNSPEC
      when "UNIX", "AF_UNIX", "PF_UNIX", "LOCAL", "AF_LOCAL", "PF_LOCAL" then Socket::AF_UNIX
      when "INET", "AF_INET", "PF_INET" then Socket::AF_INET
      when "INET6", "AF_INET6", "PF_INET6" then Socket::AF_INET6
      else
        raise SocketError, "unknown socket domain: #{name}"
      end
    end

    # @frozen
    #: (Integer | Symbol | String) -> Integer
    def coerce_socktype socktype
      return socktype if Primitive.rb_builtin_is_fixnum(socktype)
      name = if socktype.is_a?(Symbol)
        socktype.to_s
      elsif Primitive.rb_builtin_is_string(socktype)
        socktype
      elsif Primitive.rb_respond_to(socktype, :to_str)
        Primitive.coerce_to(socktype, :str)
      else
        return Primitive.coerce_to(socktype, :int)
      end
      case name
      when "STREAM", "SOCK_STREAM" then Socket::SOCK_STREAM
      when "DGRAM", "SOCK_DGRAM" then Socket::SOCK_DGRAM
      else
        raise SocketError, "unknown socket type: #{name}"
      end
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
  #: (Integer, Integer, (Integer | bool | String)) -> Integer
  def setsockopt level, optname, optval
    Primitive.rb_socket_setsockopt self, level, optname, optval
  end

  # @frozen
  #: (Integer, Integer) -> Integer
  def getsockopt level, optname
    Primitive.rb_socket_getsockopt self, level, optname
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
    AF_UNSPEC, AF_UNIX, AF_INET, AF_INET6,
    SOCK_STREAM, SOCK_DGRAM,
    SOL_SOCKET, SO_REUSEADDR, SO_ERROR, SO_KEEPALIVE,
    IPPROTO_IP, IPPROTO_TCP, IPPROTO_UDP, TCP_NODELAY,
    SHUT_RD, SHUT_WR, SHUT_RDWR,
    MSG_OOB, MSG_PEEK, MSG_DONTROUTE, MSG_DONTWAIT,
    SOMAXCONN = Primitive.rb_socket_constants

    PF_UNSPEC = AF_UNSPEC
    PF_UNIX = AF_UNIX
    PF_INET = AF_INET
    PF_INET6 = AF_INET6
  end

  include Constants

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
