require_relative "../../helper"

module FFILibC
  include ZRuby::FFI

  dlopen

  bind :strlen, [:string], :size_t
  bind :abs, [:int], :int
  bind :labs, [:long], :long
  bind :getenv, [:string], :string
  bind :strtol, [:string, :pointer, :int], :long
  bind :toupper, [:int], :int
  bind :c_strcmp, [:string, :string], :int, symbol: "strcmp"
  bind :pow, [:double, :double], :double
  bind :powf, [:float, :float], :float
  bind :ldexp, [:double, :int], :double
end

class TestFFI < ZRuby::TestCase
  def test_integer_arguments_and_results
    assert_equal 42, FFILibC.abs(-42)
    assert_equal 2**40, FFILibC.labs(-(2**40))
    assert_equal "A".ord, FFILibC.toupper("a".ord)
  end

  def test_string_arguments_and_results
    assert_equal 5, FFILibC.strlen("hello")
    assert_equal 0, FFILibC.strlen("")
    assert_equal ENV["HOME"], FFILibC.getenv("HOME")
    assert_nil FFILibC.getenv("ZRUBY_FFI_SURELY_UNSET")
  end

  def test_nil_pointer
    assert_equal 255, FFILibC.strtol("ff", nil, 16)
  end

  def test_bind_under_another_name
    assert FFILibC.c_strcmp("a", "b") < 0
    assert_equal 0, FFILibC.c_strcmp("same", "same")
  end

  def test_floating_point
    assert_equal 1024.0, FFILibC.pow(2, 10)
    assert_equal 2.25, FFILibC.powf(1.5, 2.0)
    # A double and an int land in separate register files.
    assert_equal 48.0, FFILibC.ldexp(3.0, 4)
  end

  def test_library_by_bare_name
    lib = Module.new do
      include ZRuby::FFI
      dlopen "z"
      bind :zlibVersion, [], :string
    end
    assert_kind_of String, lib.zlibVersion
  end

  def test_errors
    assert_raise(ArgumentError) { FFILibC.strlen }
    assert_raise(TypeError) { FFILibC.strlen(1) }
    assert_raise(ArgumentError) { FFILibC.strlen("a\0b") }
    assert_raise(NameError) do
      Module.new { include ZRuby::FFI; bind :zruby_ffi_no_such_function, [], :int }
    end
    assert_raise(LoadError) do
      Module.new { include ZRuby::FFI; dlopen "zruby_ffi_no_such_library" }
    end
    assert_raise(ArgumentError) do
      Module.new { include ZRuby::FFI; bind :strlen, [:wat], :int }
    end
    assert_raise(ArgumentError) do
      Module.new { include ZRuby::FFI; bind :strlen, [:int] * 7, :int }
    end
  end
end
