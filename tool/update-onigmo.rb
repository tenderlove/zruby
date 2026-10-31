#!/usr/bin/env ruby

require "fileutils"
require "shellwords"

ROOT = File.expand_path("..", __dir__)
DEFAULT_SRC = File.join(ROOT, "test/cruby")
DEFAULT_DST = File.join(ROOT, "onigmo")

def get_commit dir
  commit = `git -C #{dir.shellescape} rev-parse HEAD`.strip
  raise "failed to get commit from #{dir}" unless $?.success?
  commit
end

def copy_file src, dst
  FileUtils.mkdir_p File.dirname(dst)
  FileUtils.cp src, dst
end

def patch_file path, pairs
  content = File.read path
  pairs.each do |target, replacement|
    raise "target not found in #{path}:\n#{target}" unless content.include? target
    content = content.sub target, replacement
  end
  File.write path, content
end

def update src_dir, dst_dir
  raise "Source directory not found: #{src_dir}" unless Dir.exist? src_dir
  raise "Destination directory not found: #{dst_dir}" unless Dir.exist? dst_dir

  commit = get_commit src_dir

  %w[
    regcomp.c
    regexec.c
    regparse.c
    regsyntax.c
    regerror.c
    regenc.c
    regint.h
    regparse.h
    regenc.h
  ].each do |file|
    copy_file File.join(src_dir, file), File.join(dst_dir, file)
  end

  copy_file File.join(src_dir, "include/ruby/onigmo.h"), File.join(dst_dir, "onigmo.h")

  enc_src = File.join(src_dir, "enc")
  enc_dst = File.join(dst_dir, "enc")

  Dir.glob("*.{c,h}", base: enc_src).sort.each do |file|
    next if %w[encdb.c mktable.c].include? file
    copy_file File.join(enc_src, file), File.join(enc_dst, file)
  end

  jis_props_src = File.join(enc_src, "jis/props.h")
  jis_props_src = File.join(enc_src, "jis/props.h.blt") unless File.exist? jis_props_src
  copy_file jis_props_src, File.join(enc_dst, "jis/props.h")

  Dir.glob("unicode/*/", base: enc_src).each do |uver_dir|
    ver = File.basename(uver_dir)
    %w[casefold.h name2ctype.h].each do |h|
      src = File.join(enc_src, uver_dir, h)
      next unless File.exist? src
      copy_file src, File.join(enc_dst, "unicode", ver, h)
    end
  end

  patch_file File.join(dst_dir, "onigmo.h"), [
    [
      "#include <stddef.h>\t\t/* for size_t */\n",
      "#include <stddef.h>\t\t/* for size_t */\n#include <stdint.h>\t\t/* for uint64_t */\n"
    ]
  ]

  regint_path = File.join(dst_dir, "regint.h")
  patch_file regint_path, [
    [
      "#define USE_ST_LIBRARY\n",
      "#ifdef RUBY\n# define USE_ST_LIBRARY\n#endif\n"
    ],
    [
      "#include \"regenc.h\"\n",
      "#include \"regenc.h\"\n#include <stdbool.h>\n\n/* CRuby portability macros the engine uses but ruby/defines.h supplies. */\n#ifndef RB_GNUC_EXTENSION\n# if defined(__GNUC__)\n#  define RB_GNUC_EXTENSION __extension__\n#  define RB_GNUC_EXTENSION_BLOCK(x) __extension__ ({ x; })\n# else\n#  define RB_GNUC_EXTENSION\n#  define RB_GNUC_EXTENSION_BLOCK(x) (x)\n# endif\n#endif\n\n#ifndef UNREACHABLE_RETURN\n# if defined(__GNUC__)\n#  define UNREACHABLE_RETURN(val) __builtin_unreachable()\n# else\n#  define UNREACHABLE_RETURN(val) return (val)\n# endif\n#endif\n\n#ifdef ONIG_ESCAPE_REGEX_T_COLLISION\ntypedef OnigRegexType regex_t;\n#endif\n"
    ]
  ]

  strend_target = <<~'C'
    /* strend hash */
    typedef void hash_table_type;
    #ifdef RUBY
    # include "ruby/st.h"
    #else
    # include "st.h"
    #endif
    typedef st_data_t hash_data_type;

    extern hash_table_type* onig_st_init_strend_table_with_size(st_index_t size);
    extern int onig_st_lookup_strend(hash_table_type* table, const UChar* str_key, const UChar* end_key, hash_data_type *value);
    extern int onig_st_insert_strend(hash_table_type* table, const UChar* str_key, const UChar* end_key, hash_data_type value);
  C
  strend_replacement = <<~'C'
    /* strend hash */
    #ifdef USE_ST_LIBRARY
    typedef void hash_table_type;
    #ifdef RUBY
    # include "ruby/st.h"
    #else
    # include "st.h"
    #endif
    typedef st_data_t hash_data_type;

    extern hash_table_type* onig_st_init_strend_table_with_size(st_index_t size);
    extern int onig_st_lookup_strend(hash_table_type* table, const UChar* str_key, const UChar* end_key, hash_data_type *value);
    extern int onig_st_insert_strend(hash_table_type* table, const UChar* str_key, const UChar* end_key, hash_data_type value);
    #endif /* USE_ST_LIBRARY */
  C
  patch_file regint_path, [[strend_target, strend_replacement]]

  cesu8_target = <<~'C'
    #include "regenc.h"
    #ifdef RUBY
    # include "encindex.h"
    #endif

    #define USE_INVALID_CODE_SCHEME
  C
  cesu8_replacement = <<~'C'
    #include "regenc.h"
    #ifdef RUBY
    # include "encindex.h"
    #endif

    #ifndef ENCINDEX_UTF_8
    # define ENCINDEX_UTF_8 0
    #endif

    #define USE_INVALID_CODE_SCHEME
  C
  patch_file File.join(dst_dir, "enc/cesu_8.c"), [[cesu8_target, cesu8_replacement]]

  File.write File.join(dst_dir, "VENDORED-FROM"), "#{commit}\n"
  puts "Updated Onigmo from #{commit}"
end

src = ARGV[0] || DEFAULT_SRC
dst = ARGV[1] || DEFAULT_DST
update src, dst
