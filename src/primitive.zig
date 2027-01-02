const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const SymbolId = @import("symbol.zig").SymbolId;
const RArray = @import("array.zig").RArray;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RObject = @import("object.zig").RObject;
const RException = @import("exception.zig").RException;
const RString = @import("string.zig").RString;
const RNumeric = @import("numeric.zig").RNumeric;
const regexp = @import("regexp.zig");
const method = @import("method.zig");
const io = @import("io.zig");
const io_console = @import("io_console.zig");
const etc = @import("etc.zig");
const io_buffer = @import("io_buffer.zig");
const pty = @import("pty.zig");
const syslog = @import("syslog.zig");
const socket = @import("socket.zig");
const errno = @import("errno.zig");
const dir = @import("dir.zig");
const env = @import("env.zig");
const compar = @import("compar.zig");
const load = @import("load.zig");
const encoding = @import("encoding.zig");
const coderange = @import("encoding/coderange.zig");
const TypeSet = @import("object.zig").TypeSet;
const signal = @import("signal.zig");
const coverage = @import("coverage.zig");
const trace = @import("trace.zig");
const weak_map = @import("weak_map.zig");

pub const PrimitiveFn = *const fn (*Runtime, []const Value) Error!Value;

pub const Builtin = struct {
    name: []const u8,
    func: PrimitiveFn,
    arity: u8,
    returns: TypeSet,
    /// Whether the primitive can run Ruby. One that cannot is a leaf: the register
    /// file survives it, so a call site saves only the argument window and `ret`.
    reenters: bool = true,

    /// The only way to build a table entry. `f` takes `*Runtime` and one `Value` per
    /// argument, and its parameter count *is* the arity — so the number a call site is
    /// checked against cannot drift from what the body reads, and an argument the
    /// primitive does not declare is a compile error rather than a slice overrun.
    ///
    /// A `Value` parameter is a copy the collector does not update, the same as a
    /// native method's: hold it in a scope before allocating, or read what you need
    /// out of it first.
    pub fn of(name: []const u8, comptime f: anytype, returns: TypeSet) Builtin {
        const Fn = @TypeOf(f);
        const n = @typeInfo(Fn).@"fn".param_types.len - 1;
        const W = struct {
            fn call(rt: *Runtime, args: []const Value) Error!Value {
                std.debug.assert(args.len == n);
                var tuple: std.meta.ArgsTuple(Fn) = undefined;
                tuple[0] = rt;
                inline for (0..n) |i| tuple[i + 1] = args[i];
                return @call(.auto, f, tuple);
            }
        };
        return .{ .name = name, .func = &W.call, .arity = n, .returns = returns };
    }

    /// Mark the primitive as one that never runs Ruby, raising included.
    pub fn leaf(self: Builtin) Builtin {
        var b = self;
        b.reenters = false;
        return b;
    }
};

pub const base_table = [_]Builtin{
    Builtin.of("address_of", addressOf, .top),
    Builtin.of("rb_check_frozen", checkFrozen, .initOne(.nil)),
    Builtin.of("rb_builtin_ary_push", RArray.arrayPush, .top),
    Builtin.of("rb_builtin_ary_concat", RArray.arrayConcat, .top),
    Builtin.of("rb_ary_new_capa", RArray.builtinAryNewCapa, .initOne(.array)),
    Builtin.of("rb_ary_set_len", RArray.builtinArySetLen, .initOne(.array)),
    Builtin.of("rb_ary_append_slice", RArray.builtinAryAppendSlice, .initOne(.array)),
    Builtin.of("rb_ary_rotate_bang", RArray.builtinAryRotateBang, .initOne(.array)),
    Builtin.of("rb_builtin_io_write", io.builtinIoWrite, .top),
    Builtin.of("rb_builtin_io_copy_stream", io.builtinIoCopyStream, .top),
    Builtin.of("rb_builtin_io_read", io.builtinIoRead, .top),
    Builtin.of("rb_builtin_io_gets", io.builtinIoGets, .top),
    Builtin.of("rb_builtin_io_read_nonblock", io.builtinIoReadNonblock, .top),
    Builtin.of("rb_builtin_io_write_nonblock", io.builtinIoWriteNonblock, .top),
    Builtin.of("rb_builtin_io_pread", io.builtinIoPread, .initOne(.string)),
    Builtin.of("rb_builtin_io_pwrite", io.builtinIoPwrite, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_nonblock_p", io.builtinIoNonblockP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_io_console_get_termios", io_console.builtinGetTermios, .initOne(.string)),
    Builtin.of("rb_io_console_set_termios", io_console.builtinSetTermios, .initOne(.nil)),
    Builtin.of("rb_io_console_modify_termios", io_console.builtinModifyTermios, .top),
    Builtin.of("rb_io_console_winsize", io_console.builtinWinsize, .initOne(.array)),
    Builtin.of("rb_io_console_flush", io_console.builtinFlush, .top),
    Builtin.of("rb_io_console_ttyname", io_console.builtinTtyname, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_io_buffer_setup", io_buffer.primSetup, .initOne(.nil)),
    Builtin.of("rb_io_buffer_constants", io_buffer.primConstants, .initOne(.array)),
    Builtin.of("rb_io_buffer_init", io_buffer.primInit, .top),
    Builtin.of("rb_io_buffer_init_string", io_buffer.primInitString, .top),
    Builtin.of("rb_io_buffer_init_slice", io_buffer.primInitSlice, .top),
    Builtin.of("rb_io_buffer_copy_slice", io_buffer.primCopySlice, .top),
    Builtin.of("rb_io_buffer_copy_storage", io_buffer.primCopyStorage, .top),
    Builtin.of("rb_io_buffer_map", io_buffer.primMap, .top),
    Builtin.of("rb_io_buffer_lock", io_buffer.primLock, .top),
    Builtin.of("rb_io_buffer_unlock", io_buffer.primUnlock, .initOne(.nil)),
    Builtin.of("rb_io_buffer_lock_string", io_buffer.primLockString, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_io_buffer_release", io_buffer.primRelease, .initOne(.nil)),
    Builtin.of("rb_io_buffer_range", io_buffer.primRange, .initOne(.array)),
    Builtin.of("rb_io_buffer_flag", io_buffer.primFlag, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_io_buffer_size", io_buffer.primSize, .top),
    Builtin.of("rb_io_buffer_source", io_buffer.primSource, .top),
    Builtin.of("rb_io_buffer_valid_p", io_buffer.primValidP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_io_buffer_null_p", io_buffer.primNullP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_io_buffer_readonly_p", io_buffer.primReadonlyP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_io_buffer_locked_p", io_buffer.primLockedP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_io_buffer_describe", io_buffer.primDescribe, .initOne(.string)),
    Builtin.of("rb_io_buffer_hexdump", io_buffer.primHexdump, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_io_buffer_preview", io_buffer.primPreview, .initOne(.string)),
    Builtin.of("rb_io_buffer_free", io_buffer.primFree, .top),
    Builtin.of("rb_io_buffer_transfer", io_buffer.primTransfer, .top),
    Builtin.of("rb_io_buffer_resize", io_buffer.primResize, .top),
    Builtin.of("rb_io_buffer_advance", io_buffer.primAdvance, .top),
    Builtin.of("rb_io_buffer_type_size", io_buffer.primTypeSize, .initOne(.fixnum)),
    Builtin.of("rb_io_buffer_get_value", io_buffer.primGetValue, .top),
    Builtin.of("rb_io_buffer_get_values", io_buffer.primGetValues, .initOne(.array)),
    Builtin.of("rb_io_buffer_count", io_buffer.primCount, .top),
    Builtin.of("rb_io_buffer_values", io_buffer.primValues, .initOne(.array)),
    Builtin.of("rb_io_buffer_set_value", io_buffer.primSetValue, .top),
    Builtin.of("rb_io_buffer_set_values", io_buffer.primSetValues, .top),
    Builtin.of("rb_io_buffer_copy", io_buffer.primCopy, .top),
    Builtin.of("rb_io_buffer_set_string", io_buffer.primSetString, .top),
    Builtin.of("rb_io_buffer_get_string", io_buffer.primGetString, .initOne(.string)),
    Builtin.of("rb_io_buffer_clear", io_buffer.primClear, .top),
    Builtin.of("rb_io_buffer_compare", io_buffer.primCompare, .initOne(.fixnum)),
    Builtin.of("rb_io_buffer_p", io_buffer.primP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_io_buffer_mask", io_buffer.primMask, .top),
    Builtin.of("rb_io_buffer_mask_inplace", io_buffer.primMaskInplace, .top),
    Builtin.of("rb_io_buffer_bit_count", io_buffer.primBitCount, .top),
    Builtin.of("rb_io_buffer_check", io_buffer.primCheck, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_io_buffer_transput", io_buffer.primTransput, .initOne(.fixnum)),
    Builtin.of("rb_coverage_setup", coverage.builtinSetup, .initOne(.nil)).leaf(),
    Builtin.of("rb_coverage_count", coverage.builtinCount, .initOne(.nil)).leaf(),
    Builtin.of("rb_coverage_clear", coverage.builtinClear, .initOne(.nil)).leaf(),
    Builtin.of("rb_coverage_teardown", coverage.builtinTeardown, .initOne(.nil)).leaf(),
    Builtin.of("rb_coverage_lines", coverage.builtinLines, .initOne(.hash)).leaf(),
    Builtin.of("rb_coverage_branches", coverage.builtinBranches, .initOne(.hash)).leaf(),
    Builtin.of("rb_coverage_methods", coverage.builtinMethods, .initOne(.array)).leaf(),
    Builtin.of("rb_coverage_stub", coverage.builtinStub, .initOne(.array)),
    Builtin.of("rb_coverage_hit", coverage.builtinHit, .initOne(.nil)).leaf(),
    Builtin.of("rb_coverage_hit_once", coverage.builtinHitOnce, .initOne(.nil)).leaf(),
    Builtin.of("rb_coverage_call", coverage.builtinCall, .initOne(.nil)).leaf(),
    Builtin.of("rb_etc_constants", etc.builtinConstants, .initOne(.array)).leaf(),
    Builtin.of("rb_etc_passwd", etc.builtinPasswd, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_etc_group", etc.builtinGroup, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_etc_sysconf", etc.builtinSysconf, .initMany(&.{ .fixnum, .nil })),
    Builtin.of("rb_etc_confstr", etc.builtinConfstr, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_etc_uname", etc.builtinUname, .initOne(.array)).leaf(),
    Builtin.of("rb_etc_getlogin", etc.builtinGetlogin, .initMany(&.{ .string, .nil })).leaf(),
    Builtin.of("rb_etc_nprocessors", etc.builtinNprocessors, .initOne(.fixnum)),
    Builtin.of("rb_pty_open", pty.primOpen, .initOne(.array)),
    Builtin.of("rb_syslog_open", syslog.primOpen, .initOne(.nil)).leaf(),
    Builtin.of("rb_syslog_close", syslog.primClose, .initOne(.nil)).leaf(),
    Builtin.of("rb_syslog_setlogmask", syslog.primSetlogmask, .initOne(.fixnum)).leaf(),
    Builtin.of("rb_syslog_write", syslog.primWrite, .initOne(.nil)).leaf(),
    Builtin.of("rb_builtin_io_set_nonblock", io.builtinIoSetNonblock, .top),
    Builtin.of("rb_builtin_io_set_timeout", io.builtinIoSetTimeout, .top),
    Builtin.of("rb_builtin_io_autoclose_p", io.builtinIoAutocloseP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_builtin_io_set_autoclose", io.builtinIoSetAutoclose, .top),
    Builtin.of("rb_builtin_io_eof_p", io.builtinIoEofP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_builtin_io_wait", io.builtinIoWait, .top),
    Builtin.of("rb_builtin_io_select", io.builtinIoSelect, .top),
    Builtin.of("rb_builtin_io_close", io.primIoClose, .top),
    Builtin.of("rb_builtin_io_close_read", io.builtinIoCloseRead, .top),
    Builtin.of("rb_builtin_io_close_write", io.builtinIoCloseWrite, .top),
    Builtin.of("rb_builtin_io_closed", io.builtinIoClosed, .top),
    Builtin.of("rb_builtin_io_dup", io.builtinIoDup, .top),
    Builtin.of("rb_builtin_io_fsync", io.builtinIoFsync, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_flush", io.builtinIoFlush, .top),
    Builtin.of("rb_builtin_io_flushing_p", io.builtinIoFlushingP, .top),
    Builtin.of("rb_builtin_io_drop_flush", io.builtinIoDropFlush, .top),
    Builtin.of("rb_builtin_io_set_sync", io.builtinIoSetSync, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_builtin_io_stdio_name", io.builtinIoStdioName, .top),
    Builtin.of("rb_builtin_io_fileno", io.builtinIoFileno, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_lineno", io.builtinIoLineno, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_set_lineno", io.builtinIoSetLineno, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_pos", io.builtinIoPos, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_rewind", io.builtinIoRewind, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_seek", io.builtinIoSeek, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_sysseek", io.builtinIoSysseek, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_getbyte", io.builtinIoGetbyte, .top),
    Builtin.of("rb_builtin_io_ungetbyte", io.builtinIoUngetbyte, .top),
    Builtin.of("rb_builtin_io_close_on_exec_p", io.builtinIoCloseOnExecP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_builtin_io_set_close_on_exec", io.builtinIoSetCloseOnExec, .top),
    Builtin.of("rb_builtin_io_advise", io.builtinIoAdvise, .initOne(.nil)),
    Builtin.of("rb_builtin_io_ioctl", io.builtinIoIoctl, .initOne(.fixnum)),
    Builtin.of("rb_builtin_io_getc", io.builtinIoGetc, .top),
    Builtin.of("rb_io_reopen", io.builtinIoReopen, .top),
    Builtin.of("rb_errno_class", errno.builtinErrnoClass, .top),
    Builtin.of("rb_strerror", errno.builtinStrerror, .initOne(.string)),
    Builtin.of("rb_io_access_mode", io.builtinIoAccessMode, .initOne(.string)),
    Builtin.of("rb_io_isatty", io.builtinIoIsatty, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_builtin_file_open", io.builtinFileOpen, .top),
    Builtin.of("rb_builtin_io_pipe", io.builtinIoPipe, .top),
    Builtin.of("rb_builtin_io_mark_pipe", io.builtinIoMarkPipe, .top),
    Builtin.of("rb_builtin_io_pid", io.builtinIoPid, .top),
    Builtin.of("rb_builtin_io_for_fd", io.builtinIoForFd, .top),
    Builtin.of("rb_builtin_io_popen", io.builtinIoPopen, .top),
    Builtin.of("rb_builtin_io_external_encoding", io.builtinIoExternalEncoding, .top),
    Builtin.of("rb_builtin_io_internal_encoding", io.builtinIoInternalEncoding, .top),
    Builtin.of("rb_builtin_io_set_encoding", io.builtinIoSetEncoding, .top),
    Builtin.of("rb_builtin_io_set_encoding_by_bom", io.builtinIoSetEncodingByBom, .top),
    Builtin.of("rb_builtin_io_binmode", io.builtinIoBinmode, .top),
    Builtin.of("rb_builtin_io_binmode_p", io.builtinIoBinmodeP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_builtin_io_apply_open_opts", io.builtinIoApplyOpenOpts, .top),
    Builtin.of("rb_socket_constants", socket.builtinSocketConstants, .initOne(.nil)),
    Builtin.of("rb_socket_family", socket.builtinSocketFamily, .initOne(.fixnum)),
    Builtin.of("rb_socket_for_fd", socket.builtinSocketForFd, .top),
    Builtin.of("rb_socket_create", socket.builtinSocketCreate, .top),
    Builtin.of("rb_socket_pair", socket.builtinSocketPair, .initOne(.array)),
    Builtin.of("rb_socket_bind", socket.builtinSocketBind, .initOne(.fixnum)),
    Builtin.of("rb_socket_listen", socket.builtinSocketListen, .initOne(.fixnum)),
    Builtin.of("rb_socket_accept", socket.builtinSocketAccept, .top),
    Builtin.of("rb_socket_connect", socket.builtinSocketConnect, .initOne(.fixnum)),
    Builtin.of("rb_socket_tcp_connect", socket.builtinSocketTcpConnect, .top),
    Builtin.of("rb_socket_tcp_server", socket.builtinSocketTcpServer, .top),
    Builtin.of("rb_socket_unix_connect", socket.builtinSocketUnixConnect, .top),
    Builtin.of("rb_socket_unix_server", socket.builtinSocketUnixServer, .top),
    Builtin.of("rb_socket_shutdown", socket.builtinSocketShutdown, .initOne(.fixnum)),
    Builtin.of("rb_socket_recv", socket.builtinSocketRecv, .top),
    Builtin.of("rb_socket_send", socket.builtinSocketSend, .initOne(.fixnum)),
    Builtin.of("rb_socket_udp_send", socket.builtinSocketUdpSend, .initOne(.fixnum)),
    Builtin.of("rb_socket_udp_bind", socket.builtinSocketUdpBind, .initOne(.fixnum)),
    Builtin.of("rb_socket_udp_connect", socket.builtinSocketUdpConnect, .initOne(.fixnum)),
    Builtin.of("rb_socket_setsockopt", socket.builtinSocketSetsockopt, .initOne(.fixnum)),
    Builtin.of("rb_socket_getsockopt", socket.builtinSocketGetsockopt, .initOne(.string)),
    Builtin.of("rb_socket_addr", socket.builtinSocketAddr, .initOne(.array)),
    Builtin.of("rb_socket_unix_addr", socket.builtinSocketUnixAddr, .initOne(.array)),
    Builtin.of("rb_socket_pack_sockaddr_in", socket.builtinSocketPackSockaddrIn, .initOne(.string)),
    Builtin.of("rb_socket_unpack_sockaddr_in", socket.builtinSocketUnpackSockaddrIn, .initOne(.array)),
    Builtin.of("rb_socket_pack_sockaddr_un", socket.builtinSocketPackSockaddrUn, .initOne(.string)),
    Builtin.of("rb_socket_unpack_sockaddr_un", socket.builtinSocketUnpackSockaddrUn, .initOne(.string)),
    Builtin.of("rb_socket_accept_nonblock", socket.builtinSocketAcceptNonblock, .top),
    Builtin.of("rb_socket_connect_nonblock", socket.builtinSocketConnectNonblock, .top),
    Builtin.of("rb_socket_getaddrinfo", socket.builtinSocketGetaddrinfo, .initOne(.array)),
    Builtin.of("rb_socket_getnameinfo", socket.builtinSocketGetnameinfo, .initOne(.array)),
    Builtin.of("rb_socket_sockname", socket.builtinSocketSockname, .initOne(.string)),
    Builtin.of("rb_socket_sockaddr_info", socket.builtinSocketSockaddrInfo, .initOne(.array)),
    Builtin.of("rb_socket_recv_nonblock", socket.builtinSocketRecvNonblock, .top),
    Builtin.of("rb_socket_gethostname", socket.builtinSocketGetHostname, .initOne(.string)),
    Builtin.of("rb_socket_getservbyname", socket.builtinSocketGetservbyname, .initOne(.fixnum)),
    Builtin.of("rb_socket_getservbyport", socket.builtinSocketGetservbyport, .initOne(.string)),
    Builtin.of("rb_socket_getifaddrs", socket.builtinSocketGetifaddrs, .initOne(.array)),
    Builtin.of("rb_socket_getpeereid", socket.builtinSocketGetpeereid, .initOne(.array)),
    Builtin.of("rb_socket_sendmsg", socket.builtinSocketSendmsg, .top),
    Builtin.of("rb_socket_recvmsg", socket.builtinSocketRecvmsg, .top),
    Builtin.of("rb_file_size", io.builtinFileSize, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_file_stat", io.builtinFileStat, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_file_stat_mode", io.builtinFileStatMode, .initMany(&.{ .fixnum, .nil })),
    Builtin.of("rb_file_realpath", io.builtinFileRealpath, .initOne(.string)),
    Builtin.of("rb_file_readlink", io.builtinFileReadlink, .initOne(.string)),
    Builtin.of("rb_file_oflags", io.builtinFileOflags, .initOne(.array)),
    Builtin.of("rb_fcntl_constants", io.builtinFcntlConstants, .initOne(.array)),
    Builtin.of("rb_builtin_io_fcntl", io.builtinIoFcntl, .initOne(.fixnum)),
    Builtin.of("rb_file_access", io.builtinFileAccess, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_file_unlink", io.builtinFileUnlink, .initOne(.nil)),
    Builtin.of("rb_prepend_module", @import("class.zig").RClass.primPrependModule, .top),
    Builtin.of("rb_econv_primitive_convert", @import("econv.zig").primConvert, .initOne(.symbol)),
    Builtin.of("rb_econv_putback", @import("econv.zig").primPutback, .initOne(.string)),
    Builtin.of("rb_econv_raise", @import("econv.zig").primRaise, .top),
    Builtin.of("rb_file_chmod", io.builtinFileChmod, .initOne(.nil)),
    Builtin.of("rb_file_link", io.builtinFileLink, .initOne(.fixnum)),
    Builtin.of("rb_file_chown", io.builtinFileChown, .initOne(.nil)),
    Builtin.of("rb_file_mkfifo", io.builtinFileMkfifo, .initOne(.fixnum)),
    Builtin.of("rb_file_utime", io.builtinFileUtime, .initOne(.nil)),
    Builtin.of("rb_file_rename", io.builtinFileRename, .initOne(.fixnum)),
    Builtin.of("rb_file_truncate", io.builtinFileTruncate, .initOne(.fixnum)),
    Builtin.of("rb_io_flock", io.builtinIoFlock, .initMany(&.{ .fixnum, .false_ })),
    Builtin.of("rb_dev_split", io.builtinDevSplit, .initOne(.array)),
    Builtin.of("rb_process_groups", io.builtinProcessGroups, .initOne(.array)),
    Builtin.of("rb_process_rlimit_resource", @import("thread.zig").RProcess.primRlimitResource, .initMany(&.{ .fixnum, .nil })),
    Builtin.of("rb_process_getrlimit", @import("thread.zig").RProcess.primGetrlimit, .initOne(.array)),
    Builtin.of("rb_process_setrlimit", @import("thread.zig").RProcess.primSetrlimit, .initOne(.nil)),
    Builtin.of("rb_file_umask", io.builtinFileUmask, .initOne(.fixnum)),
    Builtin.of("rb_dir_entries", dir.builtinDirEntries, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_dir_open", dir.builtinDirOpen, .initOne(.fixnum)),
    Builtin.of("rb_dir_close", dir.builtinDirClose, .initOne(.nil)),
    Builtin.of("rb_dir_chroot", dir.builtinDirChroot, .initOne(.fixnum)),
    Builtin.of("rb_dir_mkdir", dir.builtinDirMkdir, .initOne(.fixnum)),
    Builtin.of("rb_dir_rmdir", dir.builtinDirRmdir, .initOne(.fixnum)),
    Builtin.of("rb_dir_chdir", dir.builtinDirChdir, .initOne(.fixnum)),
    Builtin.of("rb_file_fnmatch", dir.builtinFileFnmatch, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_dir_getwd", io.builtinDirGetwd, .initOne(.string)),
    Builtin.of("rb_f_backquote", io.builtinBackquote, .initOne(.array)),
    Builtin.of("rb_ary_sort", @import("sort.zig").primitiveArySort, .initOne(.array)),
    Builtin.of("rb_ary_sort_by", @import("sort.zig").primitiveArySortBy, .initOne(.array)),
    Builtin.of("rb_cmpint", compar.builtinCmpint, .initOne(.fixnum)),
    Builtin.of("rb_process_ids", io.builtinProcessIds, .top),
    Builtin.of("rb_group_member", io.builtinGroupMember, .top),
    Builtin.of("rb_builtin_str_ends_with_nl", io.builtinStrEndsWithNl, .top),
    Builtin.of("rb_builtin_str_char_at_byte", RString.builtinStrCharAtByte, .top),
    Builtin.of("rb_int2str", RNumeric.builtinInt2Str, .initOne(.string)),
    Builtin.of("rb_float_round", RNumeric.builtinFloatRound, .top),
    Builtin.of("rb_float_ldexp", RNumeric.builtinFloatLdexp, .initMany(&.{ .flonum, .heap_float })),
    Builtin.of("rb_recursion_push", recursionPush, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_recursion_pop", recursionPop, .initOne(.nil)),
    Builtin.of("rb_env_get", env.builtinEnvGet, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_env_set", env.builtinEnvSet, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_env_delete", env.builtinEnvDelete, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_env_has_key", env.builtinEnvHasKey, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_env_size", env.builtinEnvSize, .initOne(.fixnum)),
    Builtin.of("rb_env_clear", env.builtinEnvClear, .initOne(.nil)),
    Builtin.of("rb_env_pairs", env.builtinEnvPairs, .initOne(.array)),
    Builtin.of("rb_env_shift", env.builtinEnvShift, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_env_replace", env.builtinEnvReplace, .initOne(.nil)),
    Builtin.of("rb_recursion_outer", recursionOuter, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_hash_start", @import("object.zig").builtinHashStart, .initOne(.fixnum)),
    Builtin.of("rb_hash_uint", @import("object.zig").builtinHashUint, .initOne(.fixnum)),
    Builtin.of("rb_rational_raw", RNumeric.builtinRationalRaw, .initOne(.object)),
    Builtin.of("rb_complex_raw", RNumeric.builtinComplexRaw, .initOne(.object)),
    Builtin.of("rb_math_cos", RNumeric.builtinMathCos, .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_sin", RNumeric.builtinMathSin, .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_atan2", RNumeric.builtinMathAtan2, .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_exp", RNumeric.builtinMathExp, .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_log", RNumeric.builtinMathLog, .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_log2", RNumeric.builtinMathLog2, .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_tan", RNumeric.builtinMathLibm("tan"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_acos", RNumeric.builtinMathLibm("acos"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_asin", RNumeric.builtinMathLibm("asin"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_atan", RNumeric.builtinMathLibm("atan"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_cosh", RNumeric.builtinMathLibm("cosh"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_sinh", RNumeric.builtinMathLibm("sinh"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_tanh", RNumeric.builtinMathLibm("tanh"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_acosh", RNumeric.builtinMathLibm("acosh"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_asinh", RNumeric.builtinMathLibm("asinh"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_atanh", RNumeric.builtinMathLibm("atanh"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_log10", RNumeric.builtinMathLibm("log10"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_log1p", RNumeric.builtinMathLibm("log1p"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_expm1", RNumeric.builtinMathLibm("expm1"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_sqrt", RNumeric.builtinMathLibm("sqrt"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_cbrt", RNumeric.builtinMathCbrt, .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_erf", RNumeric.builtinMathLibm("erf"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_erfc", RNumeric.builtinMathLibm("erfc"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_tgamma", RNumeric.builtinMathLibm("tgamma"), .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_hypot", RNumeric.builtinMathHypot, .initMany(&.{ .flonum, .heap_float })).leaf(),
    Builtin.of("rb_math_frexp", RNumeric.builtinMathFrexp, .initOne(.array)).leaf(),
    Builtin.of("rb_math_lgamma", RNumeric.builtinMathLgamma, .initOne(.array)).leaf(),
    Builtin.of("rb_str_to_inum", RString.builtinStrToInum, .initMany(&.{ .fixnum, .bignum, .nil })),
    Builtin.of("rb_int_parse_lenient", RString.builtinIntParseLenient, .initMany(&.{ .fixnum, .bignum, .nil })),
    Builtin.of("rb_str_to_dbl", RString.builtinStrToDbl, .initMany(&.{ .flonum, .heap_float, .nil })),
    Builtin.of("rb_str_new_capa", RString.builtinStrNewCapa, .initOne(.string)),
    Builtin.of("rb_str_set_len", RString.builtinStrSetLen, .initOne(.string)),
    Builtin.of("rb_str_tr", RString.builtinStrTr, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_str_scan", RString.builtinStrScan, .initOne(.array)),
    Builtin.of("rb_str_split", RString.builtinStrSplit, .initOne(.array)),
    Builtin.of("rb_str_invalid_runs", RString.builtinStrInvalidRuns, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_str_tr_sets", RString.builtinStrTrSets, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_str_buf_append", RString.concatBang, .initOne(.string)),
    Builtin.of("rb_str_append_raw", RString.builtinStrAppendRaw, .initOne(.string)),
    Builtin.of("rb_str_affix_p", RString.builtinStrAffixP, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_str_bit_region", RString.builtinStrBitRegion, .initMany(&.{ .string, .fixnum })).leaf(),
    Builtin.of("rb_str_bitwise", RString.builtinStrBitwise, .initOne(.string)).leaf(),
    Builtin.of("rb_ary_pack", @import("pack.zig").builtinAryPack, .initOne(.string)),
    Builtin.of("rb_str_unpack", @import("pack.zig").builtinStrUnpack, .top),
    Builtin.of("rb_str_bytes", RString.strBytes, .initOne(.array)),
    Builtin.of("rb_str_chars", RString.strChars, .initOne(.array)),
    Builtin.of("rb_str_index", RString.builtinStrIndex, .initMany(&.{ .fixnum, .nil })).leaf(),
    Builtin.of("rb_str_rindex", RString.builtinStrRindex, .initMany(&.{ .fixnum, .nil })).leaf(),
    Builtin.of("rb_str_byterindex", RString.builtinStrByterindex, .initMany(&.{ .fixnum, .nil })).leaf(),
    Builtin.of("rb_str_check_byte_boundary", RString.builtinStrCheckByteBoundary, .initOne(.nil)).leaf(),
    Builtin.of("rb_reg_byteindex", @import("regexp.zig").RRegexp.builtinRegByteindex, .initMany(&.{ .fixnum, .nil })),
    Builtin.of("rb_reg_rindex", @import("regexp.zig").RRegexp.builtinRegRindex, .initMany(&.{ .fixnum, .nil })),
    Builtin.of("rb_reg_rindex_match", @import("regexp.zig").RRegexp.builtinRegRindexMatch, .top),
    Builtin.of("rb_reg_byterindex", @import("regexp.zig").RRegexp.builtinRegByterindex, .initMany(&.{ .fixnum, .nil })),
    Builtin.of("rb_reg_initialize", regexp.builtinRegInitialize, .top),
    Builtin.of("rb_reg_linear_time_p", regexp.builtinRegLinearTimeP, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_reg_timeout", regexp.builtinRegTimeout, .top).leaf(),
    Builtin.of("rb_reg_set_timeout", regexp.builtinRegSetTimeout, .initOne(.nil)).leaf(),
    Builtin.of("rb_reg_start_with_p", regexp.RRegexp.builtinRegStartWithP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_reg_match_at", regexp.RRegexp.builtinRegMatchAt, .top),
    Builtin.of("rb_match_aref", regexp.mdAref, .initMany(&.{ .string, .nil })).leaf(),
    Builtin.of("rb_match_slice", regexp.mdSlice, .initMany(&.{ .array, .nil })).leaf(),
    Builtin.of("rb_builtin_sym_to_s", symToS, .top),
    Builtin.of("rb_sym_all_symbols", symAllSymbols, .initOne(.array)),
    Builtin.of("rb_sym_inspect", symInspect, .initOne(.string)),
    Builtin.of("rb_sym_key_needs_quote", symKeyNeedsQuote, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_sym_proc_lookup", symProcLookup, .initMany(&.{ .block, .nil })).leaf(),
    Builtin.of("rb_sym_proc_store", symProcStore, .initOne(.block)),
    Builtin.of("rb_builtin_kwsplat_merge", hash.primKwsplatMerge, .top),
    Builtin.of("rb_forward_split_kw", hash.primForwardSplitKw, .top),
    Builtin.of("rb_hash_dup", hash.primHashDup, .initOne(.hash)),
    Builtin.of("rb_hash_drop_type_unless_fits", hash.primHashDropTypeUnlessFits, .initOne(.hash)),
    Builtin.of("rb_set_drop_type", hash.primSetDropType, .top).leaf(),
    Builtin.of("rb_hash_initialize_copy", hash.primHashInitializeCopy, .initOne(.hash)),
    Builtin.of("rb_hash_entry_bound", hash.primHashEntryBound, .initOne(.fixnum)).leaf(),
    Builtin.of("rb_hash_rebuilds", hash.primHashRebuilds, .initOne(.fixnum)).leaf(),
    Builtin.of("rb_set_iter_lev", hash.primSetIterLev, .initOne(.fixnum)).leaf(),
    Builtin.of("rb_set_compare_by_identity", hash.primSetCompareByIdentity, .top),
    Builtin.of("rb_hash_entry_next", hash.primHashEntryNext, .initMany(&.{ .fixnum, .nil })).leaf(),
    Builtin.of("rb_hash_entry_key", hash.primHashEntryKey, .top).leaf(),
    Builtin.of("rb_hash_entry_value", hash.primHashEntryValue, .top).leaf(),
    Builtin.of("rb_hash_entry_set_value", hash.primHashEntrySetValue, .top),
    Builtin.of("rb_hash_entry_delete", hash.primHashEntryDelete, .initOne(.nil)),
    Builtin.of("rb_hash_get_default", hash.primHashGetDefault, .top),
    Builtin.of("rb_hash_set_default", hash.primHashSetDefault, .top),
    Builtin.of("rb_hash_delete", hash.RHash.primHashDelete, .top),
    Builtin.of("rb_hash_aref_raw", hash.RHash.primHashArefRaw, .top),
    Builtin.of("rb_hash_aset_raw", hash.RHash.primHashAsetRaw, .top),
    Builtin.of("rb_hash_rehash", hash.primHashRehash, .initOne(.hash)),
    Builtin.of("rb_obj_frozen_p", RObject.objFrozenP, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_getiv", RObject.objInstanceVariableGet, .top),
    Builtin.of("rb_setiv", RObject.objInstanceVariableSet, .top),
    Builtin.of("rb_ivar_defined_p", RObject.objInstanceVariableDefinedP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_remove_ivar", RObject.objRemoveInstanceVariable, .top),
    Builtin.of("rb_obj_ivars", RObject.objInstanceVariables, .initOne(.array)),
    Builtin.of("rb_mod_cvars", RObject.modClassVariablesAt, .initOne(.array)),
    Builtin.of("rb_obj_init_copy", @import("object.zig").objInitCopy, .top),
    Builtin.of("rb_obj_clone_singleton_class", @import("object.zig").objCloneSingletonClass, .top),
    Builtin.of("rb_proc_dup", @import("refinement.zig").primitiveProcDup, .top),
    Builtin.of("rb_method_dup", method.primitiveMethodDup, .top),
    Builtin.of("rb_builtin_is_heap_object", @import("object.zig").builtinIsHeapObject, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_struct_define", @import("struct.zig").primDefine, .initOne(.nil)),
    Builtin.of("rb_struct_aref", @import("struct.zig").primAref, .top),
    Builtin.of("rb_struct_aset", @import("struct.zig").primAset, .top),
    Builtin.of("rb_struct_size", @import("struct.zig").primSize, .initOne(.fixnum)),
    Builtin.of("rb_range_init", @import("range.zig").RRange.primRangeInit, .top).leaf(),
    Builtin.of("rb_method_klass", methodKlass, .top),
    Builtin.of("rb_method_body_owner", methodBodyOwner, .top),
    Builtin.of("rb_builtin_method_p", builtinMethodP, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_class_superclass", classSuperclass, .top).leaf(),
    Builtin.of("rb_class_alloc", @import("class.zig").RClass.classAllocate, .top).leaf(),
    Builtin.of("rb_new_load_error", @import("exception.zig").RException.newLoadErrorPrimitive, .top),
    Builtin.of("rb_raise_exc", @import("exception.zig").RException.primRaiseExc, .top),
    Builtin.of("rb_exc_backtrace_locations", @import("exception.zig").RException.primBacktraceLocationsRaw, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_exc_stored_message", @import("exception.zig").RException.primStoredMessage, .top).leaf(),
    Builtin.of("rb_exc_stored_backtrace", @import("exception.zig").RException.excBacktrace, .top),
    Builtin.of("rb_exc_set_backtrace", @import("exception.zig").RException.primSetBacktrace, .initOne(.nil)),
    Builtin.of("rb_require_file", load.builtinRequireFile, .top),
    Builtin.of("rb_lazy_builtin_index", load.builtinLazyBuiltinIndex, .top),
    Builtin.of("rb_load_lazy_builtin", load.builtinLoadLazyBuiltin, .initOne(.true_)),
    Builtin.of("rb_load_file", load.builtinLoadFile, .top),
    Builtin.of("rb_iseq_compile", load.builtinIseqCompile, .top),
    Builtin.of("rb_iseq_eval", load.builtinIseqEval, .top),
    Builtin.of("rb_find_feature", load.builtinFindFeature, .top),
    Builtin.of("rb_expand_relative", load.builtinExpandRelative, .top),
    Builtin.of("rb_caller_iseq", getCallerISeq, .top),
    Builtin.of("rb_caller_method", getCallerMethod, .initMany(&.{ .symbol, .nil })),
    Builtin.of("rb_eval_compile", @import("eval.zig").primitiveEvalCompile, .top),
    Builtin.of("rb_eval_under", @import("eval.zig").primitiveEvalUnder, .top),
    Builtin.of("rb_trace_set", trace.builtinSet, .initOne(.nil)).leaf(),
    Builtin.of("rb_trace_points", trace.builtinPoints, .top).leaf(),
    Builtin.of("rb_trace_event", trace.builtinEvent, .top).leaf(),
    Builtin.of("rb_trace_set_event", trace.builtinSetEvent, .initOne(.nil)).leaf(),
    Builtin.of("rb_trace_set_busy", trace.builtinSetBusy, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_trace_code", trace.builtinCode, .top).leaf(),
    Builtin.of("rb_trace_binding", trace.builtinBinding, .top),
    Builtin.of("rb_trace_parameters", trace.builtinParameters, .initOne(.array)),
    Builtin.of("rb_trace_target", trace.builtinTarget, .top),
    Builtin.of("rb_trace_events", trace.builtinEvents, .initOne(.fixnum)).leaf(),
    Builtin.of("rb_trace_line_p", trace.builtinLineP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_binding_alloc", @import("eval.zig").primitiveBindingAlloc, .top),
    Builtin.of("rb_binding_extend", @import("eval.zig").primitiveBindingExtend, .top),
    Builtin.of("rb_proc_binding", @import("eval.zig").primitiveProcBinding, .initOne(.object)),
    Builtin.of("rb_binding_local_get", @import("eval.zig").primitiveLocalGet, .top),
    Builtin.of("rb_binding_local_set", @import("eval.zig").primitiveLocalSet, .top),
    Builtin.of("rb_binding_local_defined", @import("eval.zig").primitiveLocalDefined, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_binding_local_variables", @import("eval.zig").primitiveLocalVariables, .initOne(.array)),
    Builtin.of("rb_global_variables", @import("runtime.zig").Runtime.primitiveGlobalVariables, .initOne(.array)),
    Builtin.of("rb_binding_implicit_parameters", @import("eval.zig").primitiveImplicitParameters, .initOne(.array)),
    Builtin.of("rb_binding_implicit_parameter_get", @import("eval.zig").primitiveImplicitParameterGet, .top),
    Builtin.of("rb_binding_implicit_parameter_defined", @import("eval.zig").primitiveImplicitParameterDefined, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_binding_receiver", @import("eval.zig").primitiveReceiver, .top),
    Builtin.of("rb_binding_source_location", @import("eval.zig").primitiveSourceLocation, .initOne(.array)),
    Builtin.of("rb_file_dirname", load.builtinFileDirname, .top),
    Builtin.of("rb_file_basename", load.builtinFileBasename, .top),
    Builtin.of("rb_file_expand_path", load.builtinFileExpandPath, .top),
    Builtin.of("rb_str_sub", @import("string.zig").RString.builtinStrSub, .top),
    Builtin.of("rb_str_gsub", @import("string.zig").RString.builtinStrGsub, .top),
    Builtin.of("rb_str_downcase_fold", @import("string.zig").RString.builtinStrDowncaseFold, .initOne(.string)).leaf(),
    Builtin.of("rb_respond_to", RObject.objRespondTo, .top),
    Builtin.of("rb_check_respond_to", RObject.builtinCheckRespondTo, .top),
    Builtin.of("rb_check_funcall", RObject.builtinCheckFuncall, .top),
    Builtin.of("rb_ractor_shareable_p", @import("ractor.zig").primitiveShareableP, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_ractor_make_shareable", @import("ractor.zig").primitiveMakeShareable, .top).leaf(),
    Builtin.of("rb_ractor_new", @import("ractor.zig").primitiveNew, .top),
    Builtin.of("rb_proc_rebind", @import("ractor.zig").primitiveProcRebind, .initOne(.block)),
    Builtin.of("rb_proc_isolate", @import("ractor.zig").primitiveProcIsolate, .initOne(.block)),
    Builtin.of("rb_proc_make_shareable", @import("ractor.zig").primitiveProcMakeShareable, .initMany(&.{ .nil, .array })),
    Builtin.of("rb_ractor_copy", @import("ractor.zig").primitiveCopy, .top),
    Builtin.of("rb_ractor_wait", @import("ractor.zig").primitiveWait, .initOne(.nil)),
    Builtin.of("rb_ractor_take", @import("ractor.zig").primitiveTake, .top).leaf(),
    Builtin.of("rb_ractor_current", @import("ractor.zig").primitiveCurrent, .top).leaf(),
    Builtin.of("rb_ractor_main", @import("ractor.zig").primitiveMain, .top).leaf(),
    Builtin.of("rb_ractor_count", @import("ractor.zig").primitiveCount, .initOne(.fixnum)).leaf(),
    Builtin.of("rb_ractor_thread_group", @import("ractor.zig").primitiveThreadGroup, .top).leaf(),
    Builtin.of("rb_ractor_locals", @import("ractor.zig").primitiveLocals, .initMany(&.{ .array, .nil })).leaf(),
    Builtin.of("rb_ractor_info", @import("ractor.zig").primitiveInfo, .initOne(.array)).leaf(),
    Builtin.of("rb_ractor_default_port", @import("ractor.zig").primitiveDefaultPort, .top).leaf(),
    Builtin.of("rb_ractor_port_new", @import("ractor.zig").primitivePortNew, .top).leaf(),
    Builtin.of("rb_ractor_port_info", @import("ractor.zig").primitivePortInfo, .initOne(.array)).leaf(),
    Builtin.of("rb_ractor_port_send", @import("ractor.zig").primitivePortSend, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_ractor_port_receive", @import("ractor.zig").primitivePortReceive, .top),
    Builtin.of("rb_ractor_port_close", @import("ractor.zig").primitivePortClose, .top),
    Builtin.of("rb_ractor_select", @import("ractor.zig").primitiveSelect, .top),
    Builtin.of("rb_ractor_request", @import("ractor.zig").primitiveRequest, .initOne(.nil)),
    Builtin.of("rb_ractor_take_requests", @import("ractor.zig").primitiveTakeRequests, .initOne(.array)),
    Builtin.of("rb_loading_tables", @import("runtime.zig").Runtime.primitiveLoadingTables, .initOne(.nil)),
    Builtin.of("rb_autoload_publish", @import("class.zig").RClass.primitiveAutoloadPublish, .initOne(.nil)),
    Builtin.of("rb_feature_loaded", @import("load.zig").builtinFeatureLoaded, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_real_path", @import("load.zig").builtinRealPath, .initOne(.string)),
    Builtin.of("rb_autoload_load", @import("runtime.zig").Runtime.primitiveAutoloadLoad, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_ractor_monitor", @import("ractor.zig").primitiveMonitor, .top).leaf(),
    Builtin.of("rb_ractor_unmonitor", @import("ractor.zig").primitiveUnmonitor, .top).leaf(),
    Builtin.of("rb_exc_rescuable_p", excRescuable, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_exc_reraise", excReraise, .bottom),
    Builtin.of("rb_exc_restore_and_reraise", excRestoreAndReraise, .bottom),
    Builtin.of("rb_gvar_alias", @import("runtime.zig").Runtime.primitiveGvarAlias, .initOne(.nil)).leaf(),
    Builtin.of("rb_gvar_check", @import("runtime.zig").Runtime.primitiveGvarCheck, .top),
    Builtin.of("rb_argf_set_filename", Runtime.primitiveArgfSetFilename, .initOne(.nil)),
    Builtin.of("rb_errat_get", @import("runtime.zig").Runtime.primitiveErratGet, .top),
    Builtin.of("rb_errat_set", @import("runtime.zig").Runtime.primitiveErratSet, .top),
    Builtin.of("rb_errinfo_visible", errinfoVisible, .top).leaf(),
    Builtin.of("rb_backref_get", regexp.backrefGet, .initMany(&.{ .object, .nil })).leaf(),
    Builtin.of("rb_backref_set", regexp.backrefSet, .initMany(&.{ .object, .nil })),
    Builtin.of("rb_backref_check", regexp.backrefCheck, .initMany(&.{ .object, .nil })),
    Builtin.of("rb_backref_part", regexp.backrefPart, .initMany(&.{ .string, .nil })).leaf(),
    Builtin.of("rb_rescue_class", rescueClass, .initMany(&.{ .class, .module })),
    Builtin.of("rb_reject_block", rejectBlock, .initOne(.nil)),
    Builtin.of("rb_define_ivar_type", defineIvarType, .initOne(.nil)),
    Builtin.of("rb_check_builtin_type_names", checkBuiltinTypeNames, .initOne(.nil)),
    Builtin.of("rb_define_type_params", defineTypeParams, .initOne(.nil)),
    Builtin.of("rb_bound_types_own_new", boundTypesOwnNew, .top),
    Builtin.of("rb_define_method_type", defineMethodType, .initOne(.nil)),
    Builtin.of("rb_types_signatures", @import("types.zig").primitiveSignatures, .initOne(.array)),
    Builtin.of("rb_types_ivars", @import("types.zig").primitiveIvars, .initOne(.array)),
    Builtin.of("rb_types_bound", @import("types.zig").primitiveBoundTypes, .initOne(.array)),
    Builtin.of("rb_types_const", @import("types.zig").primitiveConst, .initMany(&.{ .class, .module, .nil })),
    Builtin.of("rb_thread_spawn", @import("thread.zig").RThread.spawnPrimitive, .top),
    Builtin.of("rb_thread_join", @import("thread.zig").RThread.joinPrimitive, .top),
    Builtin.of("rb_thread_status", @import("thread.zig").RThread.statusPrimitive, .initMany(&.{ .symbol, .false_, .nil })),
    Builtin.of("rb_thread_list", @import("thread.zig").RThread.listPrimitive, .initOne(.array)),
    Builtin.of("rb_thread_kill", @import("thread.zig").RThread.killPrimitive, .top),
    Builtin.of("rb_thread_raise", @import("thread.zig").RThread.raisePrimitive, .top),
    Builtin.of("rb_thread_wakeup", @import("thread.zig").RThread.wakeupPrimitive, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_thread_mask_push", @import("thread.zig").RThread.maskPushPrimitive, .initOne(.nil)),
    Builtin.of("rb_thread_mask_pop", @import("thread.zig").RThread.maskPopPrimitive, .initOne(.nil)),
    Builtin.of("rb_thread_pending_interrupt", @import("thread.zig").RThread.pendingInterruptPrimitive, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_thread_alive", @import("thread.zig").RThread.alivePrimitive, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_thread_pass", @import("thread.zig").RThread.passPrimitive, .top),
    Builtin.of("rb_thread_wait_key", @import("thread.zig").RThread.waitKeyPrimitive, .initOne(.fixnum)),
    Builtin.of("rb_thread_park", @import("thread.zig").RThread.parkPrimitive, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_thread_wake", @import("thread.zig").RThread.wakePrimitive, .initOne(.fixnum)),
    Builtin.of("rb_thread_sleep", @import("thread.zig").RThread.sleepPrimitive, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_thread_backtrace", @import("thread.zig").RThread.backtracePrimitive, .top),
    Builtin.of("rb_caller_locations", @import("thread.zig").RThread.callerLocationsPrimitive, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_fiber_init", @import("fiber.zig").RFiber.initPrimitive, .top),
    Builtin.of("rb_fiber_resume", @import("fiber.zig").RFiber.resumePrimitive, .top),
    Builtin.of("rb_fiber_yield", @import("fiber.zig").RFiber.yieldPrimitive, .top),
    Builtin.of("rb_fiber_current", @import("fiber.zig").RFiber.currentPrimitive, .top).leaf(),
    Builtin.of("rb_fiber_alive", @import("fiber.zig").RFiber.alivePrimitive, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_thread_fiber", @import("fiber.zig").RFiber.threadFiberPrimitive, .top),
    Builtin.of("rb_fiber_transfer", @import("fiber.zig").RFiber.transferPrimitive, .top),
    Builtin.of("rb_fiber_raise", @import("fiber.zig").RFiber.raisePrimitive, .top),
    Builtin.of("rb_fiber_kill", @import("fiber.zig").RFiber.killPrimitive, .initOne(.nil)),
    Builtin.of("rb_thread_joining", @import("thread.zig").RThread.joiningPrimitive, .top),
    Builtin.of("rb_fiber_scheduled", @import("thread.zig").RThread.fiberScheduledPrimitive, .initOne(.nil)),
    Builtin.of("rb_fiber_root", @import("fiber.zig").RFiber.rootPrimitive, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_fiber_backtrace", @import("fiber.zig").RFiber.backtracePrimitive, .initOne(.array)),
    Builtin.of("rb_fiber_status", @import("fiber.zig").RFiber.statusPrimitive, .initOne(.symbol)),
    Builtin.of("rb_marshal_dump", @import("marshal.zig").primitiveDump, .top),
    Builtin.of("rb_marshal_load", @import("marshal.zig").primitiveLoad, .top),
    Builtin.of("rb_profiler_start", @import("profiler.zig").primitiveStart, .initOne(.nil)),
    Builtin.of("rb_profiler_stop", @import("profiler.zig").primitiveStop, .initOne(.string)),
    Builtin.of("rb_zruby_json_parse", @import("json.zig").primitiveParse, .top),
    Builtin.of("rb_zruby_json_generate", @import("json.zig").primitiveGenerate, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_zruby_json_escape", @import("json.zig").primitiveEscape, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_zruby_json_float", @import("json.zig").primitiveFloat, .initOne(.string)),
    Builtin.of("rb_exit_bang", @import("exception.zig").RException.primExitBang, .top),
    Builtin.of("rb_signal_names", signal.primNames, .top),
    Builtin.of("rb_signal_number", signal.primNumber, .initOne(.fixnum)),
    Builtin.of("rb_signal_signame", signal.primSigname, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_signal_trap", signal.primTrap, .top),
    Builtin.of("rb_process_kill", signal.primKill, .initOne(.nil)),
    Builtin.of("rb_process_fork", @import("thread.zig").RProcess.primFork, .top),
    Builtin.of("rb_process_end_child", @import("exit.zig").primEndChild, .top),
    Builtin.of("rb_process_waitpid", @import("thread.zig").RProcess.primWaitpid, .top),
    Builtin.of("rb_process_getpgid", @import("thread.zig").RProcess.primGetpgid, .initOne(.fixnum)),
    Builtin.of("rb_process_setpgid", @import("thread.zig").RProcess.primSetpgid, .initOne(.fixnum)),
    Builtin.of("rb_process_getsid", @import("thread.zig").RProcess.primGetsid, .initOne(.fixnum)),
    Builtin.of("rb_process_daemon", @import("thread.zig").RProcess.primDaemon, .top),
    Builtin.of("rb_process_setsid", @import("thread.zig").RProcess.primSetsid, .initOne(.fixnum)),
    Builtin.of("rb_process_times", @import("thread.zig").RProcess.primTimes, .initOne(.array)),
    Builtin.of("rb_define_method", method.primitiveDefineMethod, .top),
    Builtin.of("rb_set_end_proc", method.primitiveSetEndProc, .initOne(.block)),
    Builtin.of("rb_caller_cref", method.primitiveCallerCref, .top),
    Builtin.of("rb_cvar_base", method.primitiveCvarBase, .top).leaf(),
    Builtin.of("rb_cref_has_refinements", @import("refinement.zig").primitiveCrefHasRefinements, .top),
    Builtin.of("rb_block_inherit_refinements", @import("refinement.zig").primitiveBlockInheritRefinements, .top),
    Builtin.of("rb_respond_to_with_cref", @import("refinement.zig").primitiveRespondToWithCref, .top),
    Builtin.of("rb_call_with_cref", @import("refinement.zig").primitiveCallWithCref, .top),
    Builtin.of("rb_symbol_proc_name", @import("refinement.zig").primitiveSymbolProcName, .top).leaf(),
    Builtin.of("rb_is_symbol_proc", @import("refinement.zig").primitiveIsSymbolProc, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_instance_exec", method.primitiveInstanceExec, .initOne(.block)),
    Builtin.of("rb_module_exec", method.primitiveModuleExec, .initOne(.block)),
    Builtin.of("rb_proc_new", method.primitiveProcNew, .top),
    Builtin.of("rb_proc_parameters", method.primitiveProcParameters, .initOne(.array)),
    Builtin.of("rb_proc_arity", method.RBlock.procArity, .initOne(.fixnum)),
    Builtin.of("rb_proc_source_location", method.primitiveProcSourceLocation, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_proc_source_range", method.primitiveProcSourceRange, .top),
    Builtin.of("rb_class_new", @import("class.zig").RClass.primitiveClassNew, .initOne(.class)),
    Builtin.of("rb_class_initialize", @import("class.zig").RClass.primitiveClassInitialize, .initOne(.class)),
    Builtin.of("rb_mod_descendants", @import("class.zig").RClass.primitiveModDescendants, .initOne(.array)),
    Builtin.of("rb_class_subclasses", @import("class.zig").RClass.primitiveClassSubclasses, .initOne(.array)),
    Builtin.of("rb_class_attached_object", @import("class.zig").RClass.primitiveClassAttachedObject, .top),
    Builtin.of("rb_mod_singleton_class_p", @import("class.zig").RClass.primitiveModSingletonClassP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_mod_dup", @import("class.zig").RClass.primitiveModDup, .top),
    Builtin.of("rb_mod_init_copy", @import("class.zig").RClass.primitiveModInitCopy, .top),
    Builtin.of("rb_mod_include_module", @import("class.zig").RClass.primitiveModIncludeModule, .top),
    Builtin.of("rb_mod_attr", @import("class.zig").RClass.primModAttr, .initOne(.array)),
    Builtin.of("rb_mod_ancestors", @import("class.zig").RClass.modAncestors, .initOne(.array)),
    Builtin.of("rb_mod_deprecate_constant", @import("class.zig").RClass.primitiveModDeprecateConstant, .top),
    Builtin.of("rb_autoload", @import("class.zig").RClass.primitiveAutoload, .top),
    Builtin.of("rb_autoload_path", @import("class.zig").RClass.primitiveAutoloadPath, .top),
    Builtin.of("rb_block_lambda", method.primitiveBlockLambda, .initOne(.block)),
    Builtin.of("rb_gc_start", @import("heap.zig").primGcStart, .top),
    Builtin.of("rb_gc_total_time", @import("heap.zig").primGcTotalTime, .top),
    Builtin.of("rb_gc_enable", @import("heap.zig").primGcEnable, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_gc_disable", @import("heap.zig").primGcDisable, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_gc_stress", @import("heap.zig").primGcStress, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_gc_pause_stress", @import("heap.zig").primGcPauseStress, .initOne(.nil)).leaf(),
    Builtin.of("rb_gc_count", @import("heap.zig").primGcCount, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_gc_implementation", @import("heap.zig").primGcImplementation, .initOne(.symbol)),
    Builtin.of("rb_gc_total_allocated", @import("heap.zig").primGcTotalAllocated, .initMany(&.{ .fixnum, .bignum })).leaf(),
    Builtin.of("rb_define_finalizer", @import("heap.zig").primDefineFinalizer, .initOne(.array)),
    Builtin.of("rb_dlopen_now_error", load.builtinDlopenNowError, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_weakmap_aref", weak_map.primAref, .top).leaf(),
    Builtin.of("rb_weakmap_key_p", weak_map.primKeyP, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_weakmap_aset", weak_map.primAset, .top),
    Builtin.of("rb_weakmap_delete", weak_map.primDelete, .top),
    Builtin.of("rb_weakmap_size", weak_map.primSize, .initOne(.fixnum)).leaf(),
    Builtin.of("rb_weakmap_entries", weak_map.primEntries, .initOne(.array)),
    Builtin.of("rb_weakmap_setup", weak_map.primSetup, .initOne(.nil)),
    Builtin.of("rb_wkmap_setup", weak_map.primKeySetup, .initOne(.nil)),
    Builtin.of("rb_wkmap_collectable", weak_map.primKeyCollectable, .initMany(&.{ .true_, .false_ })).leaf(),
    Builtin.of("rb_wkmap_candidates", weak_map.primKeyCandidates, .initOne(.array)),
    Builtin.of("rb_wkmap_store", weak_map.primKeyStore, .top),
    Builtin.of("rb_wkmap_delete", weak_map.primKeyDelete, .top),
    Builtin.of("rb_wkmap_clear", weak_map.primKeyClear, .initOne(.nil)),
    Builtin.of("rb_undefine_finalizer", @import("heap.zig").primUndefineFinalizer, .top),
    Builtin.of("rb_time_fields", @import("time.zig").builtinTimeFields, .initMany(&.{ .array, .nil })),
    Builtin.of("rb_random_urandom", @import("random.zig").builtinRandomUrandom, .top),
    Builtin.of("rb_random_seed_set", @import("random.zig").builtinRandomSeedSet, .top),
    Builtin.of("rb_random_seed", @import("random.zig").builtinRandomSeed, .top),
    Builtin.of("rb_random_ulong_limited", @import("random.zig").builtinRandomUlongLimited, .top),
    Builtin.of("rb_random_real", @import("random.zig").builtinRandomReal, .initMany(&.{ .flonum, .heap_float })),
    Builtin.of("rb_random_equal", @import("random.zig").builtinRandomEqual, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_random_copy", @import("random.zig").builtinRandomCopy, .top),
    Builtin.of("rb_random_state", @import("random.zig").builtinRandomState, .top),
    Builtin.of("rb_random_left", @import("random.zig").builtinRandomLeft, .initOne(.fixnum)),
    Builtin.of("rb_random_bytes", @import("random.zig").builtinRandomBytes, .initOne(.string)),
    Builtin.of("rb_catch_push", catchPush, .top),
    Builtin.of("rb_catch_pop", catchPop, .initOne(.nil)),
    Builtin.of("rb_throw", primThrow, .bottom),
    Builtin.of("rb_class_break_new", primClassBreakNew, .top),
    Builtin.of("rb_class_next_new", primClassNextNew, .top),
    Builtin.of("rb_class_return_new", primClassReturnNew, .top),
    Builtin.of("rb_class_jump_type", primClassJumpType, .top),
    Builtin.of("rb_class_jump_value", primClassJumpValue, .top),
    Builtin.of("rb_prism_serialize", @import("prism_backend.zig").primSerialize, .initOne(.string)),
    Builtin.of("rb_prism_parse_success_p", @import("prism_backend.zig").primParseSuccessP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_prism_errors_format", @import("prism_backend.zig").primErrorsFormat, .initMany(&.{ .nil, .array })),
    Builtin.of("rb_prism_string_query", @import("prism_backend.zig").primStringQuery, .initOne(.fixnum)),
    Builtin.of("rb_prism_version", @import("prism_backend.zig").primVersion, .initOne(.string)),
    Builtin.of("rb_prism_ast_version", @import("prism_backend.zig").primAstVersion, .initOne(.fixnum)),
    Builtin.of("rb_prism_version_supported_p", @import("prism_backend.zig").primVersionSupportedP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_psych_init", @import("psych.zig").primInit, .initOne(.nil)),
    Builtin.of("rb_zlib_adler32", @import("zlib.zig").primAdler32, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_zlib_crc32", @import("zlib.zig").primCrc32, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_zlib_crc_table", @import("zlib.zig").primCrcTable, .initOne(.array)),
    Builtin.of("rb_zlib_deflate_alloc", @import("zlib.zig").primDeflateAlloc, .top),
    Builtin.of("rb_zlib_deflate_init", @import("zlib.zig").primDeflateInit, .top),
    Builtin.of("rb_zlib_deflate_copy", @import("zlib.zig").primDeflateCopy, .top),
    Builtin.of("rb_zlib_deflate_run", @import("zlib.zig").primDeflateRun, .initOne(.nil)),
    Builtin.of("rb_zlib_deflate_store_unprocessed", @import("zlib.zig").primDeflateStoreUnprocessed, .initOne(.nil)),
    Builtin.of("rb_zlib_deflate_params", @import("zlib.zig").primDeflateParams, .initOne(.nil)),
    Builtin.of("rb_zlib_deflate_set_dictionary", @import("zlib.zig").primDeflateSetDictionary, .initOne(.string)),
    Builtin.of("rb_zlib_inflate_alloc", @import("zlib.zig").primInflateAlloc, .top),
    Builtin.of("rb_zlib_inflate_init", @import("zlib.zig").primInflateInit, .top),
    Builtin.of("rb_zlib_inflate_run", @import("zlib.zig").primInflateRun, .initOne(.nil)),
    Builtin.of("rb_zlib_inflate_set_dictionary", @import("zlib.zig").primInflateSetDictionary, .initOne(.string)),
    Builtin.of("rb_zlib_inflate_sync", @import("zlib.zig").primInflateSync, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_zlib_inflate_sync_point_p", @import("zlib.zig").primInflateSyncPointP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_zlib_zstream_detach_buffer", @import("zlib.zig").primZstreamDetachBuffer, .initOne(.string)),
    Builtin.of("rb_zlib_zstream_shift_buffer", @import("zlib.zig").primZstreamShiftBuffer, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_zlib_zstream_flush_next_in", @import("zlib.zig").primZstreamFlushNextIn, .initOne(.string)),
    Builtin.of("rb_zlib_zstream_avail_in", @import("zlib.zig").primZstreamAvailIn, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_zlib_zstream_avail_out", @import("zlib.zig").primZstreamAvailOut, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_zlib_zstream_set_avail_out", @import("zlib.zig").primZstreamSetAvailOut, .top),
    Builtin.of("rb_zlib_zstream_total_in", @import("zlib.zig").primZstreamTotalIn, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_zlib_zstream_total_out", @import("zlib.zig").primZstreamTotalOut, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_zlib_zstream_data_type", @import("zlib.zig").primZstreamDataType, .initOne(.fixnum)),
    Builtin.of("rb_zlib_zstream_adler", @import("zlib.zig").primZstreamAdler, .initMany(&.{ .fixnum, .bignum })),
    Builtin.of("rb_zlib_zstream_finished_p", @import("zlib.zig").primZstreamFinishedP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_zlib_zstream_closed_p", @import("zlib.zig").primZstreamClosedP, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_zlib_zstream_reset", @import("zlib.zig").primZstreamReset, .initOne(.nil)),
    Builtin.of("rb_zlib_zstream_end", @import("zlib.zig").primZstreamEnd, .initOne(.nil)),
    Builtin.of("rb_openssl_digest_alloc", @import("openssl.zig").primDigestAlloc, .top),
    Builtin.of("rb_openssl_digest_init", @import("openssl.zig").primDigestInit, .top),
    Builtin.of("rb_openssl_digest_copy", @import("openssl.zig").primDigestCopy, .top),
    Builtin.of("rb_openssl_digest_reset", @import("openssl.zig").primDigestReset, .top),
    Builtin.of("rb_openssl_digest_update", @import("openssl.zig").primDigestUpdate, .top),
    Builtin.of("rb_openssl_digest_finish", @import("openssl.zig").primDigestFinish, .initOne(.string)),
    Builtin.of("rb_openssl_digest_name", @import("openssl.zig").primDigestName, .initOne(.string)),
    Builtin.of("rb_openssl_digest_length", @import("openssl.zig").primDigestLength, .initOne(.fixnum)),
    Builtin.of("rb_openssl_digest_block_length", @import("openssl.zig").primDigestBlockLength, .initOne(.fixnum)),
    Builtin.of("rb_openssl_hmac_digest", @import("openssl.zig").primHmacDigest, .initOne(.string)),
    Builtin.of("rb_openssl_kdf_pbkdf2_hmac", @import("openssl.zig").primKdfPbkdf2Hmac, .initOne(.string)),
    Builtin.of("rb_openssl_kdf_scrypt", @import("openssl.zig").primKdfScrypt, .initOne(.string)),
    Builtin.of("rb_openssl_cipher_aes", @import("openssl.zig").primCipherAes, .initOne(.string)),
    Builtin.of("rb_openssl_cipher_aes_gcm", @import("openssl.zig").primCipherAesGcm, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_openssl_random_bytes", @import("openssl.zig").primRandomBytes, .initOne(.string)),
    Builtin.of("rb_openssl_fixed_length_secure_compare", @import("openssl.zig").primFixedLengthSecureCompare, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_openssl_hex_encode", @import("openssl.zig").primHexEncode, .initOne(.string)),
    Builtin.of("rb_openssl_base64_encode", @import("openssl.zig").primBase64Encode, .initOne(.string)),
    Builtin.of("rb_openssl_x509_cert_parse", @import("openssl.zig").primX509CertParse, .initOne(.array)),
    Builtin.of("rb_openssl_x509_store_alloc", @import("openssl.zig").primX509StoreAlloc, .top),
    Builtin.of("rb_openssl_x509_store_set_default_paths", @import("openssl.zig").primX509StoreSetDefaultPaths, .initOne(.nil)),
    Builtin.of("rb_openssl_x509_store_add_file", @import("openssl.zig").primX509StoreAddFile, .top),
    Builtin.of("rb_openssl_x509_store_add_cert", @import("openssl.zig").primX509StoreAddCert, .top),
    Builtin.of("rb_openssl_x509_store_verify", @import("openssl.zig").primX509StoreVerify, .initMany(&.{ .true_, .false_ })),
    Builtin.of("rb_openssl_x509_store_error", @import("openssl.zig").primX509StoreError, .initOne(.fixnum)),
    Builtin.of("rb_openssl_x509_store_error_string", @import("openssl.zig").primX509StoreErrorString, .initOne(.string)),
    Builtin.of("rb_openssl_ssl_socket_alloc", @import("openssl.zig").primSslSocketAlloc, .top),
    Builtin.of("rb_openssl_ssl_socket_connect", @import("openssl.zig").primSslSocketConnect, .top),
    Builtin.of("rb_openssl_ssl_socket_read", @import("openssl.zig").primSslSocketRead, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_openssl_ssl_socket_write", @import("openssl.zig").primSslSocketWrite, .initOne(.fixnum)),
    Builtin.of("rb_openssl_ssl_socket_close", @import("openssl.zig").primSslSocketClose, .initOne(.nil)),
    Builtin.of("rb_openssl_ssl_socket_version", @import("openssl.zig").primSslSocketVersion, .initMany(&.{ .string, .nil })),
    Builtin.of("rb_openssl_ssl_socket_cipher", @import("openssl.zig").primSslSocketCipher, .initMany(&.{ .array, .nil })),
};

const hash = @import("hash.zig");
const shape = @import("shape.zig");

pub const test_table = [_]Builtin{
    Builtin.of("rb_test_colliding_keys", hash.primCollidingKeys, .top),
    Builtin.of("rb_test_home_bin", hash.primHomeBin, .top),
    Builtin.of("rb_test_bin_counts", hash.primBinCounts, .top),
    Builtin.of("rb_test_element_kind", hash.primElementKind, .top),
    Builtin.of("rb_test_hash_shortcut", hash.primHashShortcut, .top),
    Builtin.of("rb_test_settle", @import("thread.zig").RThread.settlePrimitive, .top),
    Builtin.of("rb_shape_word_of", shape.primShapeWordOf, .top),
    Builtin.of("rb_shape_node", shape.primShapeNode, .top),
    Builtin.of("rb_shape_tree_info", shape.primShapeTreeInfo, .top),
    Builtin.of("rb_reachable_objects_from", @import("object.zig").primReachableObjectsFrom, .top),
};

pub const all_table = base_table ++ test_table;

pub const test_builtins = builtin.is_test or builtin.mode == .debug;

pub const table = base_table ++ if (test_builtins) test_table else [_]Builtin{};

pub const Inlined = enum {
    /// `Primitive.rb_builtin_is_string(x)` -> whether `x` is a String. The type test
    /// CRuby's `puts` and `rb_obj_as_string` use, which `is_a?(String)` cannot stand in
    /// for because `is_a?` is redefinable and CRuby's check is not.
    rb_builtin_is_string,

    /// `Primitive.rb_builtin_is_array(x)` -> whether `x` is an Array.
    rb_builtin_is_array,

    rb_builtin_alen,

    rb_builtin_is_fixnum,

    rb_builtin_is_proc,

    rb_builtin_fixsign,

    rb_ensure_cmp,

    /// `Primitive.rb_obj_class(x)` -> `x`'s real class (skipping singleton classes).
    rb_obj_class,

    pub fn lookup(name: []const u8) ?Inlined {
        return std.meta.stringToEnum(Inlined, name);
    }

    /// Argument count, counting an explicit `self` if the primitive takes one.
    pub fn arity(self: Inlined) u8 {
        return switch (self) {
            .rb_builtin_alen, .rb_builtin_is_string, .rb_builtin_is_array, .rb_builtin_is_fixnum, .rb_builtin_is_proc, .rb_builtin_fixsign, .rb_obj_class => 1,
            .rb_ensure_cmp => 3,
        };
    }
};

fn getCallerISeq(rt: *Runtime) Error!Value {
    if (rt.vm.callerIseq()) |iseq| {
        return Value.fromHeapPtr(iseq);
    } else {
        return Value.qnil;
    }
}

fn getCallerMethod(rt: *Runtime, callee: Value) Error!Value {
    return rt.vm.callerMethodName(callee.isTruthy());
}

/// 2-level paged LUT in `Runtime.sym_proc_cache` indexed by `SymbolId.staticIndex()`.
/// Directory maps `idx >> 6` to a 512 B `ArrayBuffer` page of 64 `Proc` slots, so
/// sparse high-index static symbols only allocate their page.
pub const sym_lut_shift = 6;
pub const sym_lut_page_syms = 1 << sym_lut_shift;

pub inline fn symLutGet(dir_v: Value, idx: usize) Value {
    if (!dir_v.isHeapObject()) return Value.qnil;
    const pages = dir_v.cast(ArrayBuffer);
    const page_idx = idx >> sym_lut_shift;
    if (page_idx >= pages.len) return Value.qnil;
    const page_v = pages.get(page_idx);
    if (!page_v.isHeapObject()) return Value.qnil;
    return page_v.cast(ArrayBuffer).get(idx & (sym_lut_page_syms - 1));
}

fn symLutPut(rt: *Runtime, idx: usize, proc_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const p = scope.holdRef(proc_v);

    const page_idx = idx >> sym_lut_shift;
    const need_pages = page_idx + 1;
    if (!rt.sym_proc_cache.isHeapObject() or rt.sym_proc_cache.cast(ArrayBuffer).len < need_pages) {
        const old_len: usize = if (rt.sym_proc_cache.isHeapObject()) rt.sym_proc_cache.cast(ArrayBuffer).len else 0;
        var new_cap: usize = @max(old_len, 16);
        while (new_cap < need_pages) new_cap *= 2;
        const fresh = try ArrayBuffer.init(rt, new_cap);
        const dst = fresh.cast(ArrayBuffer);
        if (rt.sym_proc_cache.isHeapObject()) {
            for (rt.sym_proc_cache.cast(ArrayBuffer).slice()) |v| dst.push(rt.heap, v);
        }
        while (dst.len < new_cap) dst.push(rt.heap, Value.qnil);
        rt.sym_proc_cache = fresh;
    }

    if (!rt.sym_proc_cache.cast(ArrayBuffer).get(page_idx).isHeapObject()) {
        const page = try ArrayBuffer.init(rt, sym_lut_page_syms);
        const pb = page.cast(ArrayBuffer);
        for (0..sym_lut_page_syms) |_| pb.push(rt.heap, Value.qnil);
        const dir_v = rt.sym_proc_cache;
        rt.heap.writeRef(dir_v, &dir_v.cast(ArrayBuffer).slice()[page_idx], page);
    }

    const page_v = rt.sym_proc_cache.cast(ArrayBuffer).get(page_idx);
    const slots = page_v.cast(ArrayBuffer).slice();
    rt.heap.writeRef(page_v, &slots[idx & (sym_lut_page_syms - 1)], p.get());
    return p.get();
}

/// Paged LUT lookup in `Runtime.sym_proc_cache`. Dynamic symbols skip the LUT.
fn symProcLookup(rt: *Runtime, sym: Value) Error!Value {
    if (!sym.isStaticSymbol()) return Value.qnil;
    return symLutGet(rt.sym_proc_cache, sym.staticSymbolId().staticIndex());
}

/// Finalizes a `Symbol#to_proc` proc: marks `symbol_proc` on the header, and for
/// unrefined static symbols caches it in `Runtime.sym_proc_cache`. Fast 1-arg /
/// 2-arg blocks are prebuilt at load time in `Shared.sym_fast`.
fn symProcStore(rt: *Runtime, sym: Value, proc: Value, cache_it: Value) Error!Value {
    proc.cast(method.RBlock).markSymbolProc();
    if (!sym.isStaticSymbol() or !cache_it.isTruthy()) return proc;
    return symLutPut(rt, sym.staticSymbolId().staticIndex(), proc);
}

fn symToS(rt: *Runtime, sym: Value) Error!Value {
    return rt.symString(sym);
}

fn symAllSymbols(rt: *Runtime) Error!Value {
    const DynamicSymbolTable = @import("symbol.zig").DynamicSymbolTable;
    const syms = &rt.shared.symbols;
    const n_static = syms.staticCount();
    const n_dynamic = if (DynamicSymbolTable.current(rt)) |t| t.liveCount() else 0;
    const scope = rt.newScope();
    defer scope.release();
    const arr = scope.hold(RArray, try RArray.init(rt, n_static + n_dynamic, rt.cArray));
    for (0..n_static) |i| {
        arr.ptr().pushPresized(rt.heap, Value.fromSymbolId(syms.staticIdAt(i)));
    }
    if (DynamicSymbolTable.current(rt)) |t0| {
        const tbl = scope.hold(DynamicSymbolTable, Value.fromHeapPtr(t0));
        const cap = tbl.ptr().cap;
        for (0..cap) |i| {
            const k = @atomicLoad(Value, &tbl.ptr().slots()[i], .acquire);
            if (k.isHeapObject()) try arr.ptr().push(rt, k);
        }
    }
    return arr.get();
}

pub fn formatSymbolInspectBytes(rt: *Runtime, name: []const u8, idx: encoding.Enc, out: *std.ArrayList(u8)) std.mem.Allocator.Error!encoding.Enc {
    try out.append(rt.mem, ':');
    if (symbolIsBareName(name, idx)) {
        try out.appendSlice(rt.mem, name);
        return idx;
    }
    // An ASCII-only symbol is US-ASCII in CRuby, so its control characters
    // inspect as `\xHH`, not `\uHHHH`.
    const inspect_enc: encoding.Enc = if (coderange.searchNonAscii(name) == null) .ascii_8bit else idx;
    try RString.inspectInto(rt.mem, out, name, inspect_enc);
    return .utf_8;
}

pub fn formatSymbolInspect(rt: *Runtime, id: SymbolId, out: *std.ArrayList(u8)) std.mem.Allocator.Error!encoding.Enc {
    return formatSymbolInspectBytes(rt, rt.shared.symbols.nameOf(id), rt.symbolEncoding(id), out);
}

fn symInspect(rt: *Runtime, sym: Value) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    const idx = try formatSymbolInspectBytes(rt, rt.symName(sym), rt.symEncoding(sym), &out);
    return rt.newStringIn(out.items, idx);
}

fn symbolIsBareName(name: []const u8, idx: encoding.Enc) bool {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return false;
    if (idx != .utf_8 and coderange.searchNonAscii(name) != null) return false;
    if (!symbolPrintable(name, idx)) return false;

    const bare_ops = [_][]const u8{
        "<", "<=", "<=>", "<<", ">",   ">=", ">>", "==", "===", "=~",
        "*", "**", "+",   "+@", "-",   "-@", "|",  "^",  "&",   "/",
        "%", "~",  "`",   "[]", "[]=", "!",  "!=", "!~",
    };
    for (bare_ops) |op| {
        if (std.mem.eql(u8, name, op)) return true;
    }

    var p: usize = 0;
    const Kind = enum { global, instance, class, local_or_const };
    var kind: Kind = .local_or_const;
    if (name[0] == '$') {
        if (isSpecialGlobalName(name[1..], idx)) return true;
        kind = .global;
        p = 1;
    } else if (name[0] == '@') {
        if (name.len > 1 and name[1] == '@') {
            kind = .class;
            p = 2;
        } else {
            kind = .instance;
            p = 1;
        }
    }

    if (p >= name.len) return false;
    if (name[p] < 0x80 and !std.ascii.isAlphabetic(name[p]) and name[p] != '_') return false;
    const enc = encoding.onig.encodingFor(idx);
    while (p < name.len) {
        const b = name[p];
        if (b < 0x80) {
            if (std.ascii.isAlphanumeric(b) or b == '_') {
                p += 1;
                continue;
            }
            break;
        }
        switch (encoding.onig.preciseLen(enc, name[p..])) {
            .char => |len| p += len,
            else => return false,
        }
    }
    if (p == name.len) return true;
    if (p + 1 == name.len and kind == .local_or_const and (name[p] == '!' or name[p] == '?' or name[p] == '=')) return true;
    return false;
}

fn isSpecialGlobalName(rest: []const u8, idx: encoding.Enc) bool {
    if (rest.len == 0) return false;
    if (rest.len == 1 and std.mem.indexOfScalar(u8, "~*$?!@/\\;,.=:<>\"&`'+0", rest[0]) != null) return true;
    if (rest[0] == '-') {
        const after = rest[1..];
        if (after.len == 0) return false;
        if (after[0] < 0x80) return after.len == 1 and (std.ascii.isAlphanumeric(after[0]) or after[0] == '_');
        const enc = encoding.onig.encodingFor(idx);
        return switch (encoding.onig.preciseLen(enc, after)) {
            .char => |len| len == after.len,
            else => false,
        };
    }
    for (rest) |b| {
        if (!std.ascii.isDigit(b)) return false;
    }
    return true;
}

fn symbolPrintable(name: []const u8, idx: encoding.Enc) bool {
    const onig = encoding.onig;
    const enc = onig.encodingFor(idx);
    var p: usize = 0;
    while (p < name.len) {
        const n = switch (onig.preciseLen(enc, name[p..])) {
            .char => |len| len,
            else => return false,
        };
        const c = enc.mbc_to_code.?(name.ptr + p, name.ptr + name.len, enc);
        if (enc.is_code_ctype.?(c, onig.c.ONIGENC_CTYPE_PRINT, enc) == 0) return false;
        p += n;
    }
    return true;
}

fn symKeyNeedsQuote(rt: *Runtime, sym: Value) Error!Value {
    return Value.fromBool(symbolKeyNeedsQuote(rt.symName(sym)));
}

fn symbolKeyNeedsQuote(name: []const u8) bool {
    const onig = encoding.onig;
    if (name.len == 0) return true;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_' or name[0] >= 0x80)) return true;
    const enc = onig.encodingFor(.utf_8);
    var p: usize = 0;
    while (p < name.len) {
        const b = name[p];
        if (b < 0x80) {
            if (std.ascii.isAlphanumeric(b) or b == '_') {
                p += 1;
            } else if ((b == '?' or b == '!') and p + 1 == name.len) {
                return false;
            } else return true;
            continue;
        }
        const n = switch (onig.preciseLen(enc, name[p..])) {
            .char => |len| len,
            .needmore, .invalid => return true,
        };
        const c = enc.mbc_to_code.?(name.ptr + p, name.ptr + name.len, enc);
        if (enc.is_code_ctype.?(c, onig.c.ONIGENC_CTYPE_PRINT, enc) == 0) return true;
        p += n;
    }
    return false;
}

test "a symbol key is bare only as an identifier with one optional trailing ? or !" {
    for ([_][]const u8{ "a", "_x1", "Foo", "a?", "b!", "caf\xc3\xa9" }) |name|
        try std.testing.expect(!symbolKeyNeedsQuote(name));
    for ([_][]const u8{ "", "1a", "a b", "a=", "a?!", "?", "+", "[]", "<=>", "@a", "$a", "!", "a-b", "a\x00", "\xff" }) |name|
        try std.testing.expect(symbolKeyNeedsQuote(name));
}

fn methodKlass(_: *Runtime, m: Value) Error!Value {
    return m.cast(method.RMethodObj).klass;
}

fn methodBodyOwner(_: *Runtime, m: Value) Error!Value {
    return m.cast(method.RMethodObj).entry.cast(method.RMethod).owner;
}

fn builtinMethodP(rt: *Runtime, recv: Value, owner: Value, mid: Value) Error!Value {
    const mid_id = mid.trySymbolId() orelse return Value.qfalse;
    const found = rt.findMethod(recv, mid_id) orelse return Value.qfalse;
    const m = found.cast(method.RMethod);
    return Value.fromBool(m.builtin and m.owner == owner);
}

/// `Primitive.rb_class_superclass(cls)` — the next *real* class up, skipping the
/// iclasses spliced in by `include`. `BasicObject`'s super is nil.
fn classSuperclass(rt: *Runtime, cls: Value) Error!Value {
    const s = cls.superclassOf();
    if (s == Value.qnil and @import("class.zig").RClass.isUninitialized(rt, cls)) return rt.raiseWith(rt.eTypeError, "uninitialized class");
    return s;
}

/// Resolve a `Primitive.<name>` call to its table index, or null if unknown.
pub fn indexOf(tbl: []const Builtin, name: []const u8) ?u16 {
    @setEvalBranchQuota(20_000);
    for (tbl, 0..) |b, i| {
        if (std.mem.eql(u8, b.name, name)) return @intCast(i);
    }
    return null;
}

/// `Primitive.rb_check_frozen(obj)`: raises a `FrozenError` if `obj` is frozen.
fn checkFrozen(rt: *Runtime, obj: Value) Error!Value {
    if (obj.isFrozen()) return rt.raiseFrozen(obj);
    return Value.qnil;
}

/// `Primitive.address_of(obj)` — `obj`'s current heap address as an Integer, for
/// `Object#inspect`'s `#<Class:0xADDR>`. Under a moving collector this changes
/// across collections, exactly like CRuby's inspect address.
/// `Primitive.rb_recursion_push(:mid, obj, pair)`: false when `mid` is already
/// running on `obj` (and `pair`) on this thread, which is the recursion
/// `rb_exec_recursive` reports; otherwise it is entered, and the caller owes a
/// `rb_recursion_pop` with the same arguments from an `ensure`. `pair` is nil for
/// an unpaired guard.
fn recursionPush(rt: *Runtime, mid: Value, obj: Value, pair: Value) Error!Value {
    const ec = rt.current_thread.cast(@import("thread.zig").RThread).state.?.ec();
    return Value.fromBool(try ec.recursionPush(rt.mem, mid, obj, pair));
}

fn recursionPop(rt: *Runtime, mid: Value, obj: Value, pair: Value) Error!Value {
    rt.current_thread.cast(@import("thread.zig").RThread).state.?.ec().recursionPop(mid, obj, pair);
    return Value.qnil;
}

fn recursionOuter(rt: *Runtime, mid: Value) Error!Value {
    const ec = rt.current_thread.cast(@import("thread.zig").RThread).state.?.ec();
    for (ec.recursion_guard.items) |e| {
        if (e.mid.raw() == mid.raw()) return Value.qfalse;
    }
    return Value.qtrue;
}

fn catchPush(rt: *Runtime, tag: Value) Error!Value {
    const ec = rt.vm.ec;
    const fp = ec.fp.?;
    try ec.catch_tags.append(rt.mem, .{ .tag = tag, .fp = fp });
    return tag;
}

fn catchPop(rt: *Runtime) Error!Value {
    const ec = rt.vm.ec;
    const fp = ec.fp.?;
    while (ec.catch_tags.items.len > 0 and ec.catch_tags.items[ec.catch_tags.items.len - 1].fp >= fp) {
        _ = ec.catch_tags.pop();
    }
    return Value.qnil;
}

fn primThrow(rt: *Runtime, tag: Value, val: Value) Error!Value {
    const ec = rt.vm.ec;
    var i: usize = ec.catch_tags.items.len;
    while (i > 0) {
        i -= 1;
        const entry = ec.catch_tags.items[i];
        if (entry.fp < ec.sp and entry.tag.raw() == tag.raw()) {
            const err = rt.vm.throwLeave(entry.fp, val);
            return switch (err) {
                error.RubyException => error.RubyException,
                error.OutOfMemory => error.OutOfMemory,
                error.NotImplemented => error.NotImplemented,
                error.InvalidOpcode, error.EmptyISeq => error.NotImplemented,
            };
        }
    }
    const scope = rt.newScope();
    defer scope.release();
    const t = scope.holdRef(tag);
    const v = scope.holdRef(val);
    const msg = scope.holdRef(try rt.newString("uncaught throw %p"));
    const exc = try rt.callRuby(rt.eUncaughtThrowError, "new", &.{ t.get(), v.get(), msg.get() });
    return rt.raiseException(exc);
}

fn primClassBreakNew(rt: *Runtime, val: Value) Error!Value {
    return try RException.init(rt, rt.cClassBreak, val);
}

fn primClassNextNew(rt: *Runtime, val: Value) Error!Value {
    return try RException.init(rt, rt.cClassNext, val);
}

fn primClassReturnNew(rt: *Runtime, val: Value) Error!Value {
    return try RException.init(rt, rt.cClassReturn, val);
}

fn primClassJumpType(rt: *Runtime, val: Value) Error!Value {
    if (!val.isHeapObject() or !val.isLayout(.exception)) return Value.qfalse;
    const cls = val.classOf();
    if (cls == rt.cClassBreak) return Value.fromInt(1);
    if (cls == rt.cClassNext) return Value.fromInt(2);
    if (cls == rt.cClassReturn) return Value.fromInt(3);
    return Value.qfalse;
}

fn primClassJumpValue(_: *Runtime, val: Value) Error!Value {
    if (val.isHeapObject() and val.isLayout(.exception)) {
        return val.cast(RException).message;
    }
    return Value.qnil;
}

/// What a `rescue` clause may test: anything but a leave or a fatal error in flight,
/// which no class matches, not even `Object`.
fn excRescuable(rt: *Runtime, exc: Value) Error!Value {
    if (!exc.isHeapObject()) return Value.qtrue;
    const class = exc.classOf();
    return Value.fromBool(class != rt.cThrowData and class != rt.cFatal and class != rt.cThreadKill and class != rt.cClassBreak and class != rt.cClassNext and class != rt.cClassReturn);
}

/// Carry on unwinding with an exception that no `rescue` clause matched, or that an
/// `ensure` ran for.
fn excReraise(rt: *Runtime, exc: Value) Error!Value {
    rt.ec().errinfo = exc;
    return error.RubyException;
}

/// Unwinding out of a `rescue` arm via a `ThrowData` (`throw`, non-local `return`
/// or `break`): update its saved `errinfo` to what was in flight before the
/// `begin..rescue`, leaving real raised exceptions untouched.
fn excRestoreAndReraise(rt: *Runtime, exc: Value, saved: Value) Error!Value {
    if (exc.isHeapObject() and exc.classOf() == rt.cThrowData) {
        rt.heap.writeRef(exc, &exc.cast(RException).backtrace, saved);
    }
    rt.ec().errinfo = exc;
    return error.RubyException;
}

fn defineIvarType(rt: *Runtime, cls: Value, name: Value, atoms: Value, class_path: Value, param: Value) Error!Value {
    const RIvarType = @import("class.zig").RIvarType;
    const bits: @import("object.zig").TypeSet.Bits = @intCast(atoms.toInt());
    const path = if (class_path.isNil()) Value.absent else class_path;
    const p: u8 = if (param.isNil()) RIvarType.no_param else @intCast(param.toInt());
    try @import("class.zig").RClass.setIvarType(cls, rt, try rt.symToId(name), bits, p, path, rt.currentCref());
    return Value.qnil;
}

/// `names` are builtins an annotation named bare, so it was compiled as them.
fn checkBuiltinTypeNames(rt: *Runtime, names: Value) Error!Value {
    const RClass = @import("class.zig").RClass;
    for (names.cast(RArray).slice()) |n| {
        const id = try rt.symToId(n);
        const hit = rt.crefConstGet(rt.currentCref(), id) orelse continue;
        const top = rt.cObject.cast(RClass).constLookupEntry(id) orelse continue;
        if (hit.value == top.value) continue;
        var buf: [128]u8 = undefined;
        const name = rt.shared.symbols.nameOf(id);
        const owner = hit.owner.cast(RClass).class2name(&buf);
        const err = rt.raisef(rt.eTypeError, "the type `{s}` means ::{s}, but {s}::{s} shadows it here; write ::{s} or {s}::{s}", .{ name, name, owner, name, name, owner, name });
        return if (err == error.RubyException) rt.raiseFatal() else err;
    }
    return Value.qnil;
}

/// `Box.new #: Box[...]` on a class whose `new` is its own, which may not even
/// allocate, so there is nothing to bind.
fn boundTypesOwnNew(rt: *Runtime, cls: Value) Error!Value {
    var buf: [128]u8 = undefined;
    const name = if (cls.isClass()) cls.cast(@import("class.zig").RClass).class2name(&buf) else rt.nameOfClassOf(cls);
    return rt.raisef(rt.eTypeError, "can't bind type arguments: {s} defines its own `new`", .{name});
}

fn defineTypeParams(rt: *Runtime, cls: Value, params: Value) Error!Value {
    try @import("class.zig").RClass.setTypeParams(cls, rt, params);
    return Value.qnil;
}

fn defineMethodType(
    rt: *Runtime,
    recv_or_nil: Value,
    name_sym: Value,
    is_singleton: Value,
    spec_val: Value,
) Error!Value {
    const method_mod = @import("method.zig");
    const class_mod = @import("class.zig");
    const IdTable = @import("id_table.zig").IdTable;

    const scope = rt.newScope();
    defer scope.release();
    const cr = scope.holdRef(rt.currentCref());
    const spec = scope.holdRef(spec_val);

    const target_cls = if (is_singleton == Value.qtrue)
        try rt.singletonClassOf(recv_or_nil)
    else
        try cr.get().cast(method_mod.RCRef).definitionTarget(rt);

    if (!target_cls.isHeapObject()) return Value.qnil;
    const mt_val = target_cls.resolveIClass().cast(class_mod.RClass).method_table;
    if (!mt_val.isHeapObject()) return Value.qnil;
    const mid_id = name_sym.trySymbolId() orelse return Value.qnil;
    const m_val = mt_val.cast(IdTable).get(mid_id) orelse return Value.qnil;
    const def_ref = scope.holdRef(m_val.cast(method_mod.RMethod).def);

    const mt = try method_mod.RMethodType.init(rt, cr.get(), spec.get());
    rt.heap.writeRef(def_ref.get(), &def_ref.get().cast(method_mod.RMethodDef).method_type, mt);
    return Value.qnil;
}

/// A class a `rescue` clause names, checked before anything calls its `===`.
fn rescueClass(rt: *Runtime, class: Value) Error!Value {
    if (class.isClass() or class.isModule()) return class;
    return rt.raiseWith(rt.eTypeError, "class or module required for rescue clause");
}

/// `def m(&nil)`'s prologue: a passed block is an error.
fn rejectBlock(rt: *Runtime, blk: Value) Error!Value {
    if (blk.isNil()) return Value.qnil;
    return rt.raiseWith(rt.eArgumentError, "no block accepted");
}

/// `$!`: the exception being handled, as Ruby sees it. A `throw` or `break` on its
/// way out is no exception at all, and a fatal error shows the one it carries.
fn errinfoVisible(rt: *Runtime, exc: Value) Error!Value {
    return rt.visibleErrinfo(exc);
}

fn addressOf(_: *Runtime, obj: Value) Error!Value {
    const addr: i64 = @bitCast(obj.raw());
    return Value.fromIntChecked(addr) orelse Value.fromInt(0);
}
