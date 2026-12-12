# frozen_string_literal: true

module Etc
  VERSION = "1.4.6"

  SC_ARG_MAX, SC_CHILD_MAX, SC_CLK_TCK, SC_NGROUPS_MAX, SC_OPEN_MAX, SC_STREAM_MAX,
    SC_TZNAME_MAX, SC_VERSION, SC_PAGESIZE, SC_RE_DUP_MAX, SC_LINE_MAX, SC_IOV_MAX,
    SC_GETPW_R_SIZE_MAX, SC_GETGR_R_SIZE_MAX, SC_LOGIN_NAME_MAX, SC_TTY_NAME_MAX,
    SC_NPROCESSORS_CONF, SC_NPROCESSORS_ONLN, SC_PHYS_PAGES, SC_HOST_NAME_MAX,
    SC_SYMLOOP_MAX, CS_PATH = ZRuby::Etc.sysconf_constants
  SC_PAGE_SIZE = SC_PAGESIZE

  if RUBY_PLATFORM.include?("darwin")
    Passwd = Struct.new(:name, :passwd, :uid, :gid, :gecos, :dir, :shell, :change, :uclass, :expire)
  else
    Passwd = Struct.new(:name, :passwd, :uid, :gid, :gecos, :dir, :shell)
  end
  Group = Struct.new(:name, :passwd, :gid, :mem)

  class Passwd
    extend Enumerable

    def self.each
      return enum_for(:each) unless block_given?
      Etc.passwd { |pw| yield pw }
      self
    end
  end

  class Group
    extend Enumerable

    def self.each
      return enum_for(:each) unless block_given?
      Etc.group { |gr| yield gr }
      self
    end
  end

  @passwd_iterating = false
  @group_iterating = false

  class << self
    def __iterate kind, struct
      ivar = :"@#{kind}_iterating"
      raise RuntimeError, "parallel #{kind} iteration" if instance_variable_get(ivar)
      instance_variable_set(ivar, true)
      begin
        ZRuby::Etc.public_send(kind, 2)
        while (fields = ZRuby::Etc.public_send(kind, 1))
          yield struct.new(*fields)
        end
      ensure
        ZRuby::Etc.public_send(kind, 3)
        instance_variable_set(ivar, false)
      end
    end
    private :__iterate
  end

  module_function

  def getlogin
    ZRuby::Etc.getlogin || ENV["USER"]
  end

  def getpwuid uid = Process.uid
    uid = ZRuby::Etc.to_id(uid)
    fields = ZRuby::Etc.passwd(0, uid) or raise ArgumentError, "can't find user for #{uid}"
    Passwd.new(*fields)
  end

  def getpwnam name
    str = String.try_convert(name) or raise TypeError, "no implicit conversion of #{name.class} into String"
    fields = ZRuby::Etc.passwd(0, str) or raise ArgumentError, "can't find user for #{str}"
    Passwd.new(*fields)
  end

  def getgrgid gid = Process.gid
    gid = ZRuby::Etc.to_id(gid)
    fields = ZRuby::Etc.group(0, gid) or raise ArgumentError, "can't find group for #{gid}"
    Group.new(*fields)
  end

  def getgrnam name
    str = String.try_convert(name) or raise TypeError, "no implicit conversion of #{name.class} into String"
    fields = ZRuby::Etc.group(0, str) or raise ArgumentError, "can't find group for #{str}"
    Group.new(*fields)
  end

  def passwd
    if block_given?
      Etc.send(:__iterate, :passwd, Passwd) { |pw| yield pw }
    else
      getpwent
    end
  end

  def getpwent
    fields = ZRuby::Etc.passwd(1)
    fields && Passwd.new(*fields)
  end

  def setpwent
    ZRuby::Etc.passwd(2)
  end

  def endpwent
    ZRuby::Etc.passwd(3)
  end

  def group
    if block_given?
      Etc.send(:__iterate, :group, Group) { |gr| yield gr }
    else
      getgrent
    end
  end

  def getgrent
    fields = ZRuby::Etc.group(1)
    fields && Group.new(*fields)
  end

  def setgrent
    ZRuby::Etc.group(2)
  end

  def endgrent
    ZRuby::Etc.group(3)
  end

  def sysconf name
    ZRuby::Etc.sysconf(Integer(name))
  end

  def confstr name
    ZRuby::Etc.confstr(Integer(name))
  end

  def nprocessors
    ZRuby::Etc.nprocessors
  end

  def sysconfdir
    "/etc"
  end

  def systmpdir
    if RUBY_PLATFORM.include?("darwin")
      # _CS_DARWIN_USER_TEMP_DIR
      dir = ZRuby::Etc.confstr(65537) rescue nil
      return dir if dir && !dir.empty?
    end
    "/tmp"
  end

  def uname
    sysname, nodename, release, version, machine = ZRuby::Etc.uname
    { sysname:, nodename:, release:, version:, machine: }
  end
end
