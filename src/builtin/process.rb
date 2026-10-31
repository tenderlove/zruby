module Process
  class Status
    attr_reader :pid

    def initialize pid, status
      @pid = pid
      @status = status
    end

    def to_i
      @status
    end

    def to_s
      "#<Process::Status: pid #{@pid} exit #{@status >> 8}>"
    end

    def inspect
      to_s
    end

    def exited?
      (@status & 0x7f) == 0
    end

    def exitstatus
      exited? ? ((@status >> 8) & 0xff) : nil
    end

    def signaled?
      s = @status & 0x7f
      s != 0 && s != 0x7f
    end

    def termsig
      signaled? ? (@status & 0x7f) : nil
    end

    def success?
      exitstatus == 0
    end
  end

  def self.fork &block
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

  def self.wait pid = -1, flags = 0
    pid = Primitive.coerce_to(pid, :long)
    flags = Primitive.coerce_to(flags, :long)
    pair = Primitive.rb_process_waitpid(pid, flags)
    return nil if pair.nil?
    status = Process::Status.new(pair[0], pair[1])
    $? = status
    pair[0]
  end

  def self.waitpid pid = -1, flags = 0
    wait pid, flags
  end

  def self.wait2 pid = -1, flags = 0
    pid = Primitive.coerce_to(pid, :long)
    flags = Primitive.coerce_to(flags, :long)
    pair = Primitive.rb_process_waitpid(pid, flags)
    return nil if pair.nil?
    status = Process::Status.new(pair[0], pair[1])
    $? = status
    [pair[0], status]
  end

  def self.waitpid2 pid = -1, flags = 0
    wait2 pid, flags
  end
end

module Kernel
  def fork &block
    Process.fork(&block)
  end

  module_function :fork
end
