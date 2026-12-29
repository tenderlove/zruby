module Process
  # @rbs!
  #   def self.pid: () -> Integer
  #   def self.ppid: () -> Integer
  #   def self.clock_gettime: (untyped, ?Symbol?) -> (Float | Integer)
  #   def self.clock_getres: (untyped, ?Symbol?) -> (Float | Integer)

  class Status
    # @rbs!
    #   def pid: () -> Integer

    attr_reader :pid

    # @frozen
    #: (Integer, Integer) -> void
    def initialize pid, status
      @pid = pid
      @status = status
      freeze
    end

    # Like Process.wait, but returns the child's status and leaves $? alone. If
    # there is nothing to wait for, or waiting fails, the status has the pid -1.
    # @frozen
    #: (?Integer, ?Integer) -> Process::Status?
    def self.wait pid = -1, flags = 0
      pid = Primitive.coerce_to(pid, :long)
      flags = Primitive.coerce_to(flags, :long)
      begin
        pair = Primitive.rb_process_waitpid(pid, flags)
      rescue SystemCallError
        pair = [-1, 0]
      end
      pair.nil? ? nil : Process::Status.new(pair[0], pair[1])
    end

    # @frozen
    #: () -> Integer
    def to_i
      (@status || 0)
    end

    # @frozen
    #: () -> String
    def to_s
      out = "pid #{@pid || 0}"
      if stopped?
        out << " stopped " << signal_text(stopsig)
      elsif signaled?
        out << " " << signal_text(termsig)
      elsif exited?
        out << " exit #{exitstatus}"
      end
      out << " (core dumped)" if coredump?
      out
    end

    # @frozen
    #: () -> String
    def inspect
      name = Primitive.rb_obj_class(self).name
      @pid.nil? ? "#<#{name}: uninitialized>" : "#<#{name}: #{to_s}>"
    end

    # @frozen
    #: () -> bool
    def coredump?
      signaled? && ((@status || 0) & 0x80) != 0
    end

    # @frozen
    #: () -> bool
    def exited?
      ((@status || 0) & 0x7f) == 0
    end

    # @frozen
    #: () -> Integer?
    def exitstatus
      exited? ? (((@status || 0) >> 8) & 0xff) : nil
    end

    # @frozen
    #: () -> bool
    def signaled?
      s = (@status || 0) & 0x7f
      s != 0 && s != 0x7f
    end

    # @frozen
    #: () -> Integer?
    def termsig
      signaled? ? ((@status || 0) & 0x7f) : nil
    end

    # @frozen
    #: () -> bool
    def stopped?
      ((@status || 0) & 0xff) == 0x7f
    end

    # @frozen
    #: () -> Integer?
    def stopsig
      stopped? ? (((@status || 0) >> 8) & 0xff) : nil
    end

    # @frozen
    #: () -> bool?
    def success?
      exited? ? exitstatus == 0 : nil
    end

    private

    #: (Integer) -> String
    def signal_text sig
      name = Signal.signame(sig)
      name ? "SIG#{name} (signal #{sig})" : "signal #{sig}"
    end
  end

  # Sets the process title and returns it. The title isn't shown to the OS yet
  # (+ps+ keeps the original command line).
  # @frozen
  #: (String) -> String
  def self.setproctitle title
    title = String.try_convert(title) or raise TypeError, "no implicit conversion of #{title.class} into String"
    @proctitle = title
  end

  # nil only when ZRuby is embedded without a program.
  # @frozen
  #: () -> String?
  def self.argv0
    @argv0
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
  #: (untyped) -> [Integer, Integer]
  def self.getrlimit resource
    Primitive.rb_process_getrlimit(rlimit_resource(resource))
  end

  # @frozen
  #: (untyped, untyped, ?untyped) -> nil
  def self.setrlimit resource, soft, hard = nil
    resource = rlimit_resource(resource)
    soft = rlimit_value(soft)
    hard = nil.equal?(hard) ? soft : rlimit_value(hard)
    Primitive.rb_process_setrlimit(resource, soft, hard)
  end

  class << self
    private

    # The name in `obj`, a Symbol or what converts to a String, or nil.
    # @frozen
    #: (untyped) -> String?
    def rlimit_name obj
      ::Symbol === obj ? obj.name : String.try_convert(obj)
    end

    # @frozen
    #: (untyped) -> Integer
    def rlimit_resource obj
      name = rlimit_name(obj)
      return Primitive.coerce_to(obj, :long) if name.nil?
      Primitive.rb_process_rlimit_resource(name) || raise(ArgumentError, "invalid resource name: #{name}")
    end

    # A negative limit wraps around, as it does in C.
    # @frozen
    #: (untyped) -> Integer
    def rlimit_value obj
      case name = rlimit_name(obj)
      when nil
        # Not `coerce_to`, whose Integers are too small for RLIM_INFINITY.
        value = Primitive.rb_respond_to(obj, :to_int) ? obj.to_int : Primitive.coerce_to(obj, :long)
        raise TypeError, "can't convert #{obj.class} into Integer (#{obj.class}#to_int gives #{value.class})" unless ::Integer === value
        raise RangeError, "bignum too big to convert into 'unsigned long long'" unless value.between?(-(2**63), 2**64 - 1)
        value & (2**64 - 1)
      when "INFINITY" then RLIM_INFINITY
      when "SAVED_MAX" then RLIM_SAVED_MAX
      when "SAVED_CUR" then RLIM_SAVED_CUR
      else raise ArgumentError, "invalid resource value: #{name}"
      end
    end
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
  def self.exit status = true
    Kernel.exit(status)
  end

  # @frozen
  #: (?untyped) -> bot
  def self.exit! status = false
    Kernel.exit!(status)
  end

  # @frozen
  #: (?string) -> bot
  def self.abort msg = no_msg = true
    no_msg ? Kernel.abort : Kernel.abort(msg)
  end

  # @frozen
  #: () ?{ () -> void } -> Integer?
  def self.fork &block
    # The child has a copy of what is buffered, and must not write it again.
    $stdout.flush
    $stderr.flush
    # Through `_fork`, so a library that prepends its own (to reconnect after a fork,
    # say) sees every fork.
    pid = Process._fork
    if pid == 0
      Primitive.send(Fiber, :forget_scheduler)
      if block
        begin
          block.call
          returned = true
        rescue Exception => e
          nil
        ensure
          # Doesn't return.
          Primitive.rb_process_end_child(returned, e)
        end
      end
      nil
    else
      pid
    end
  end

  # Forks the process: the child's pid in the parent, 0 in the child. `fork`
  # calls this, and a library may override it to run code around every fork.
  #: () -> Integer
  def self._fork
    raise Ractor::IsolationError, "can not fork from non-main Ractors" unless Ractor.main?
    Primitive.rb_process_fork
  end

  # @frozen
  #: (?bool?, ?bool?) -> Integer
  def self.daemon nochdir = nil, noclose = nil
    { noclose:, nochdir: }.each do |name, val|
      raise ArgumentError, "expected true or false as #{name}: #{val.inspect}" unless nil.equal?(val) || true.equal?(val) || false.equal?(val)
    end
    raise Ractor::IsolationError, "can not fork from non-main Ractors" unless Ractor.main?
    # The child has a copy of what is buffered, and must not write it again.
    $stdout.flush
    $stderr.flush
    Primitive.rb_process_daemon(nochdir, noclose)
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
    status = wait_for(pid, flags)
    return nil if status.nil?
    $? = status
    status.pid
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
    status = wait_for(pid, flags)
    return nil if status.nil?
    $? = status
    [status.pid, status]
  end

  # @frozen
  #: (Integer, Integer) -> Process::Status?
  def self.wait_for pid, flags
    if flags & WNOHANG == 0
      scheduler = Fiber.current_scheduler
      if !scheduler.nil? && Primitive.rb_respond_to(scheduler, :process_wait)
        status = scheduler.process_wait(pid, flags)
        return status if status.nil? || Process::Status === status
        name = status == true || status == false ? status.inspect : status.class
        raise TypeError, "wrong argument type #{name} (expected Process::Status)"
      end
    end
    pair = Primitive.rb_process_waitpid(pid, flags)
    pair.nil? ? nil : Process::Status.new(pair[0], pair[1])
  end
  private_class_method :wait_for

  # @frozen
  #: (?Integer, ?Integer) -> [Integer, Process::Status]?
  def self.waitpid2 pid = -1, flags = 0
    wait2 pid, flags
  end

  # Waits for every child, and returns each one's pid and status.
  # @frozen
  #: () -> Array[[Integer, Process::Status]]
  def self.waitall
    result = []
    begin
      # Nil is what a fiber scheduler can say, and then there is nothing to go on for.
      while (waited = wait2)
        result << waited
      end
    rescue Errno::ECHILD
    end
    result
  end

  # @frozen
  #: (untyped) -> Integer
  def self.getpgid pid
    Primitive.rb_process_getpgid(Primitive.coerce_to(pid, :long))
  end

  # @frozen
  #: () -> Integer
  def self.getpgrp
    Primitive.rb_process_getpgid(0)
  end

  # @frozen
  #: (untyped, untyped) -> Integer
  def self.setpgid pid, pgid
    Primitive.rb_process_setpgid(Primitive.coerce_to(pid, :long), Primitive.coerce_to(pgid, :long))
  end

  # @frozen
  #: () -> Integer
  def self.setpgrp
    Primitive.rb_process_setpgid(0, 0)
  end

  # @frozen
  #: (?untyped) -> Integer
  def self.getsid pid = 0
    Primitive.rb_process_getsid(Primitive.coerce_to(pid, :long))
  end

  # @frozen
  #: () -> Integer
  def self.setsid
    Primitive.rb_process_setsid
  end

  # @frozen
  #: () -> Process::Tms
  def self.times
    Tms.new(*Primitive.rb_process_times)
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
