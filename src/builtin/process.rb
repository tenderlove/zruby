module Process
  class Status
    attr_reader :pid

    # @frozen
    #: (Integer, Integer) -> void
    def initialize pid, status
      @pid = pid
      @status = status
    end

    # @frozen
    #: () -> Integer
    def to_i
      @status
    end

    # @frozen
    #: () -> String
    def to_s
      "#<Process::Status: pid #{@pid} exit #{@status >> 8}>"
    end

    # @frozen
    #: () -> String
    def inspect
      to_s
    end

    # @frozen
    #: () -> bool
    def exited?
      (@status & 0x7f) == 0
    end

    # @frozen
    #: () -> Integer?
    def exitstatus
      exited? ? ((@status >> 8) & 0xff) : nil
    end

    # @frozen
    #: () -> bool
    def signaled?
      s = @status & 0x7f
      s != 0 && s != 0x7f
    end

    # @frozen
    #: () -> Integer?
    def termsig
      signaled? ? (@status & 0x7f) : nil
    end

    # @frozen
    #: () -> bool
    def stopped?
      (@status & 0xff) == 0x7f
    end

    # @frozen
    #: () -> Integer?
    def stopsig
      stopped? ? ((@status >> 8) & 0xff) : nil
    end

    # @frozen
    #: () -> bool?
    def success?
      exited? ? exitstatus == 0 : nil
    end
  end

  # @frozen
  #: () -> Integer
  def self.uid
    Primitive.rb_process_ids[0]
  end

  # @frozen
  #: () -> Integer
  def self.euid
    Primitive.rb_process_ids[1]
  end

  # @frozen
  #: () -> Integer
  def self.gid
    Primitive.rb_process_ids[2]
  end

  # @frozen
  #: () -> Integer
  def self.egid
    Primitive.rb_process_ids[3]
  end

  # @frozen
  #: () -> Array[Integer]
  def self.groups
    Primitive.rb_process_groups
  end

  # @frozen
  #: (*untyped, **untyped) -> bot
  def self.exec *args, **opts
    Kernel.exec(*args, **opts)
  end

  # @frozen
  #: (*untyped, **untyped) -> Integer
  def self.spawn *args, **opts
    Kernel.spawn(*args, **opts)
  end

  # @frozen
  #: (?untyped) -> bot
  def self.exit! status = false
    Kernel.exit!(status)
  end

  # @frozen
  #: () ?{ () -> void } -> Integer?
  def self.fork &block
    raise Ractor::IsolationError, "can not fork from non-main Ractors" unless Ractor.main?
    pid = Primitive.rb_process_fork
    if pid == 0
      if block
        begin
          block.call
        rescue SystemExit => e
          exit! e.status
        rescue Exception => e
          $stderr.puts "#{e.class}: #{e.message}"
          exit! 1
        end
        exit! 0
      end
      nil
    else
      pid
    end
  end

  # @frozen
  #: () -> Process::Status?
  def self.last_status
    $?
  end

  # @frozen
  #: (?Integer, ?Integer) -> Integer?
  def self.wait pid = -1, flags = 0
    pid = Primitive.coerce_to(pid, :long)
    flags = Primitive.coerce_to(flags, :long)
    pair = Primitive.rb_process_waitpid(pid, flags)
    return nil if pair.nil?
    status = Process::Status.new(pair[0], pair[1])
    $? = status
    pair[0]
  end

  # @frozen
  #: (?Integer, ?Integer) -> Integer?
  def self.waitpid pid = -1, flags = 0
    wait pid, flags
  end

  # @frozen
  #: (?Integer, ?Integer) -> [Integer, Process::Status]?
  def self.wait2 pid = -1, flags = 0
    pid = Primitive.coerce_to(pid, :long)
    flags = Primitive.coerce_to(flags, :long)
    pair = Primitive.rb_process_waitpid(pid, flags)
    return nil if pair.nil?
    status = Process::Status.new(pair[0], pair[1])
    $? = status
    [pair[0], status]
  end

  # @frozen
  #: (?Integer, ?Integer) -> [Integer, Process::Status]?
  def self.waitpid2 pid = -1, flags = 0
    wait2 pid, flags
  end

  # @frozen
  #: (Integer) -> Thread
  def self.detach pid
    pid = Primitive.coerce_to(pid, :long)
    thread = Thread.new do
      pair = Primitive.rb_process_waitpid(pid, 0)
      Process::Status.new(pair[0], pair[1]) if pair
    rescue Errno::ECHILD
      nil
    end
    thread[:pid] = pid
    thread.define_singleton_method(:pid) { pid }
    thread
  end
end

module Kernel
  # @frozen
  #: () ?{ () -> void } -> Integer?
  def fork &block
    Process.fork(&block)
  end

  module_function :fork
end
