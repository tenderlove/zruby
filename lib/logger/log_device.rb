# frozen_string_literal: true

require_relative "period"

class Logger
  class LogDevice
    include Period

    attr_reader :dev
    attr_reader :filename
    include MonitorMixin

    def initialize log = nil, shift_age: nil, shift_size: nil, shift_period_suffix: nil,
      binmode: false, reraise_write_errors: [], skip_header: false
      @dev = @filename = @shift_age = @shift_size = @shift_period_suffix = nil
      @binmode = binmode
      @reraise_write_errors = reraise_write_errors
      @skip_header = skip_header
      mon_initialize
      set_dev log
      set_file shift_age, shift_size, shift_period_suffix if @filename
    end

    #: (untyped) -> untyped
    def write message
      handle_write_errors "writing" do
        synchronize do
          if @shift_age && @dev.respond_to?(:stat)
            handle_write_errors("shifting") { check_shift_log }
          end
          handle_write_errors("writing") { @dev.write message }
        end
      end
    end

    #: () -> untyped
    def close
      begin
        synchronize do
          @dev.close rescue nil
        end
      rescue Exception
        @dev.close rescue nil
      end
    end

    #: (?untyped, ?shift_age: untyped, ?shift_size: untyped, ?shift_period_suffix: untyped, ?binmode: untyped) -> self
    def reopen log = nil, shift_age: nil, shift_size: nil, shift_period_suffix: nil, binmode: nil
      log ||= @filename if @filename
      @binmode = binmode unless binmode.nil?
      if log
        synchronize do
          if @filename && @dev
            @dev.close rescue nil
            @filename = nil
          end
          set_dev log
          set_file shift_age, shift_size, shift_period_suffix if @filename
        end
      end
      self
    end

    private

    MODE = File::WRONLY | File::APPEND
    MODE_TO_OPEN = if File.const_defined?(:SHARE_DELETE)
      MODE | File::SHARE_DELETE | File::BINARY
    else
      MODE | File::BINARY
    end
    MODE_TO_CREATE = MODE_TO_OPEN | File::CREAT | File::EXCL

    def set_dev log
      if log.respond_to?(:write) && log.respond_to?(:close)
        @dev = log
        if log.respond_to?(:path) && (path = log.path)
          @filename = path if File.exist?(path)
        end
      else
        @dev = open_logfile(log)
        @filename = log
      end
    end

    def set_file shift_age, shift_size, shift_period_suffix
      @shift_age = shift_age || @shift_age || 7
      @shift_size = shift_size || @shift_size || 1048576
      @shift_period_suffix = shift_period_suffix || @shift_period_suffix || "%Y%m%d"

      unless @shift_age.is_a?(Integer)
        base_time = @dev.respond_to?(:stat) ? @dev.stat.mtime : Time.now
        @next_rotate_time = next_rotate_time(base_time, @shift_age)
      end
    end

    if MODE_TO_OPEN == MODE
      def fixup_mode dev
        dev
      end
    else
      def fixup_mode dev
        return dev if @binmode
        dev.autoclose = false
        old_dev = dev
        dev = File.new(dev.fileno, mode: MODE, path: dev.path)
        old_dev.close
        dev
      end
    end

    def open_logfile filename
      begin
        dev = File.open(filename, MODE_TO_OPEN)
      rescue Errno::ENOENT
        create_logfile filename
      else
        dev = fixup_mode(dev)
        dev.sync = true
        dev.binmode if @binmode
        dev
      end
    end

    def create_logfile filename
      begin
        logdev = File.open(filename, MODE_TO_CREATE)
        logdev.flock File::LOCK_EX
        logdev = fixup_mode(logdev)
        logdev.sync = true
        logdev.binmode if @binmode
        add_log_header logdev unless @skip_header
        logdev.flock File::LOCK_UN
        logdev
      rescue Errno::EEXIST
        open_logfile filename
      end
    end

    def handle_write_errors mesg
      yield
    rescue *@reraise_write_errors
      raise
    rescue
      warn "log #{mesg} failed. #{$!}"
    end

    def add_log_header file
      if file.size == 0
        file.write "# Logfile created on #{Time.now} by #{Logger::ProgName}\n"
      end
    end

    def check_shift_log
      if @shift_age.is_a?(Integer)
        if @filename && @shift_age > 0 && @dev.stat.size > @shift_size
          lock_shift_log { shift_log_age }
        end
      else
        now = Time.now
        if now >= @next_rotate_time
          @next_rotate_time = next_rotate_time(now, @shift_age)
          lock_shift_log { shift_log_period previous_period_end(now, @shift_age) }
        end
      end
    end

    def lock_shift_log
      retry_limit = 8
      retry_sleep = 0.1
      begin
        File.open @filename, MODE_TO_OPEN do |lock|
          lock.flock File::LOCK_EX
          if File.identical?(@filename, lock) && File.identical?(lock, @dev)
            yield
          else
            @dev.close rescue nil
            @dev = open_logfile(@filename)
          end
        end
        true
      rescue Errno::ENOENT
        if retry_limit <= 0
          warn "log rotation inter-process lock failed. #{$!}"
        else
          sleep retry_sleep
          retry_limit -= 1
          retry_sleep *= 2
          retry
        end
      end
    rescue
      warn "log rotation inter-process lock failed. #{$!}"
    end

    def shift_log_age
      (@shift_age - 3).downto 0 do |i|
        if File.exist?("#{@filename}.#{i}")
          File.rename "#{@filename}.#{i}", "#{@filename}.#{i + 1}"
        end
      end
      shift_log_file "#{@filename}.0"
    end

    def shift_log_period period_end
      suffix = period_end.strftime(@shift_period_suffix)
      age_file = "#{@filename}.#{suffix}"
      if File.exist?(age_file)
        idx = 0
        while idx < 100
          idx += 1
          age_file = "#{@filename}.#{suffix}.#{idx}"
          break unless File.exist?(age_file)
        end
      end
      shift_log_file age_file
    end

    def shift_log_file shifted
      stat = @dev.stat
      @dev.close rescue nil
      File.rename @filename, shifted
      @dev = create_logfile(@filename)
      mode = stat.mode
      uid = stat.uid
      gid = stat.gid
      begin
        @dev.chmod mode if mode
        mode = nil
        @dev.chown uid, gid
      rescue Errno::EPERM
        if mode
          # failed to chmod, nothing more to try
        elsif uid
          uid = nil
          retry
        end
      end
      true
    end
  end
end
