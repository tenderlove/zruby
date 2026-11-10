module Signal
  # @frozen
  #: () -> Hash
  def self.list
    h = {}
    Primitive.rb_signal_names.each { |pair| h[pair[0]] = pair[1] }
    h
  end

  # @frozen
  #: (Integer) -> String?
  def self.signame signo
    Primitive.rb_signal_signame(Primitive.coerce_to(signo, :long))
  end

  # @frozen
  #: (untyped, ?untyped) ?{ (Integer) -> void } -> untyped
  def self.trap sig, *args, &block
    raise ArgumentError, "wrong number of arguments (given #{args.size + 1}, expected 1..2)" if args.size > 1
    if args.empty?
      raise ArgumentError, "tried to create Proc object without a block" if block.nil?
      command = block
    else
      command = args[0]
    end
    signo = Primitive.rb_signal_number(sig)

    kind = :ruby
    if command.nil?
      # Ignored, like "IGNORE", but the next `trap` answers nil rather than a name.
      kind = :ignore_nil
    elsif Primitive.rb_builtin_is_string(command)
      if command.empty? || command == "SIG_IGN" || command == "IGNORE"
        kind = :ignore
      elsif command == "SIG_DFL" || command == "DEFAULT"
        kind = :default
      elsif command == "SYSTEM_DEFAULT"
        kind = :system_default
      elsif command == "EXIT"
        raise NotImplementedError, "trap with \"EXIT\" needs SystemExit"
      else
        raise NotImplementedError, "trap with a String of Ruby code"
      end
    end
    Primitive.rb_signal_trap(signo, kind, command)
  end
end

module Kernel
  # @frozen
  #: (untyped, ?untyped) ?{ (Integer) -> void } -> untyped
  def trap(...)
    Signal.trap(...)
  end

  private :trap
end

module Process
  # @frozen
  #: (untyped, *Integer) -> Integer
  def self.kill sig, *pids
    raise ArgumentError, "wrong number of arguments (given 1, expected 2+)" if pids.empty?
    signo = Primitive.rb_signal_number(sig)
    pids.each { |pid| Primitive.rb_process_kill(signo, Primitive.coerce_to(pid, :long)) }
    pids.size
  end
end
