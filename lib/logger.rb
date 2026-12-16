# frozen_string_literal: true

# Adapted for ZRuby from the logger gem (1.7.0).
#
# Copyright (C) 2000-2003, 2005, 2008, 2011  NAKAMURA, Hiroshi <nahi@ruby-lang.org>.
#
# You can redistribute it and/or modify it under the same terms of Ruby's
# license; either the dual license version in 2003, or any later version.

require "fiber"
require "monitor"

require_relative "logger/version"
require_relative "logger/formatter"
require_relative "logger/log_device"
require_relative "logger/severity"
require_relative "logger/errors"

class Logger
  ProgName = "#{File.basename(__FILE__)}/v#{VERSION}"

  include Severity

  #: () -> untyped
  def level
    level_override[level_key] || @level
  end

  #: (untyped) -> untyped
  def level= severity
    @level = Severity.coerce(severity)
  end

  #: (untyped) { () -> untyped } -> untyped
  def with_level severity
    prev = level_override[level_key]
    level_override[level_key] = Severity.coerce(severity)
    begin
      yield
    ensure
      if prev
        level_override[level_key] = prev
      else
        level_override.delete level_key
      end
    end
  end

  attr_accessor :progname

  #: (untyped) -> untyped
  def datetime_format= datetime_format
    @default_formatter.datetime_format = datetime_format
  end

  #: () -> untyped
  def datetime_format
    @default_formatter.datetime_format
  end

  attr_accessor :formatter

  alias_method :sev_threshold, :level
  alias_method :sev_threshold=, :level=

  #: () -> bool
  def debug? = level <= DEBUG

  #: () -> Integer
  def debug! = self.level = DEBUG

  #: () -> bool
  def info? = level <= INFO

  #: () -> Integer
  def info! = self.level = INFO

  #: () -> bool
  def warn? = level <= WARN

  #: () -> Integer
  def warn! = self.level = WARN

  #: () -> bool
  def error? = level <= ERROR

  #: () -> Integer
  def error! = self.level = ERROR

  #: () -> bool
  def fatal? = level <= FATAL

  #: () -> Integer
  def fatal! = self.level = FATAL

  def initialize logdev, shift_age = 0, shift_size = 1048576, level: DEBUG,
    progname: nil, formatter: nil, datetime_format: nil,
    binmode: false, shift_period_suffix: "%Y%m%d",
    reraise_write_errors: [], skip_header: false
    self.level = level
    self.progname = progname
    @default_formatter = Formatter.new
    self.datetime_format = datetime_format
    self.formatter = formatter
    @logdev = nil
    @level_override = {}
    if logdev && logdev != File::NULL
      @logdev = LogDevice.new(
        logdev,
        shift_age: shift_age,
        shift_size: shift_size,
        shift_period_suffix: shift_period_suffix,
        binmode: binmode,
        reraise_write_errors: reraise_write_errors,
        skip_header: skip_header
      )
    end
  end

  #: (?untyped, ?untyped, ?untyped, ?shift_period_suffix: untyped, ?binmode: untyped) -> self
  def reopen logdev = nil, shift_age = nil, shift_size = nil, shift_period_suffix: nil, binmode: nil
    @logdev&.reopen(
      logdev,
      shift_age: shift_age,
      shift_size: shift_size,
      shift_period_suffix: shift_period_suffix,
      binmode: binmode
    )
    self
  end

  #: (untyped, ?untyped, ?untyped) ?{ () -> untyped } -> bool
  def add severity, message = nil, progname = nil
    severity ||= UNKNOWN
    return true if @logdev.nil? || severity < level
    progname = @progname if progname.nil?
    if message.nil?
      if block_given?
        message = yield
      else
        message = progname
        progname = @progname
      end
    end
    @logdev.write format_message(format_severity(severity), Time.now, progname, message)
    true
  end
  alias_method :log, :add

  #: (untyped) -> untyped
  def << msg
    @logdev&.write msg
  end

  #: (?untyped) ?{ () -> untyped } -> untyped
  def debug progname = nil, &block
    add DEBUG, nil, progname, &block
  end

  #: (?untyped) ?{ () -> untyped } -> untyped
  def info progname = nil, &block
    add INFO, nil, progname, &block
  end

  #: (?untyped) ?{ () -> untyped } -> untyped
  def warn progname = nil, &block
    add WARN, nil, progname, &block
  end

  #: (?untyped) ?{ () -> untyped } -> untyped
  def error progname = nil, &block
    add ERROR, nil, progname, &block
  end

  #: (?untyped) ?{ () -> untyped } -> untyped
  def fatal progname = nil, &block
    add FATAL, nil, progname, &block
  end

  #: (?untyped) ?{ () -> untyped } -> untyped
  def unknown progname = nil, &block
    add UNKNOWN, nil, progname, &block
  end

  #: () -> untyped
  def close
    @logdev&.close
  end

  private

  SEV_LABEL = %w[DEBUG INFO WARN ERROR FATAL ANY].freeze

  def format_severity severity
    SEV_LABEL[severity] || "ANY"
  end

  def level_override
    unless defined?(@level_override)
      bad = self.class.instance_method(:initialize)
      file, line = bad.source_location
      Kernel.warn <<~";;;", uplevel: 2
        Logger not initialized properly
        #{file}:#{line}: info: #{bad.owner}##{bad.name}: \
        does not call super probably
      ;;;
    end
    @level_override ||= {}
  end

  def level_key
    Fiber.current
  end

  def format_message severity, datetime, progname, msg
    (@formatter || @default_formatter).call severity, datetime, progname, msg
  end
end
