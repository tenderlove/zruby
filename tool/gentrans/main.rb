# Builds the transcoder tries from the CRuby checkout's enc/trans with its own
# tool/transcode-tblgen.rb, and writes them as transcode.bin plus a Zig index.
#
#   ruby tool/gentrans/main.rb CRUBY_DIR OUT_DIR
#
# An encoder out of UTF-8 is stored as the inverse of its decoder plus the
# codepoints where they disagree. GB18030's four-byte area and UTF8-MAC's
# Hangul become functions rather than rows.

cruby_dir, out_dir = ARGV
abort "usage: #{$0} CRUBY_DIR OUT_DIR" unless cruby_dir && out_dir

require "erb"

VERBOSE_MODE = 0
OUTPUT_PREFIX = +""
load File.join(cruby_dir, "tool/transcode-tblgen.rb")
TRANSCODE_GENERATED_BYTES_CODE = ArrayCode.new("unsigned char", "byte_array")
TRANSCODE_GENERATED_WORDS_CODE = ArrayCode.new("unsigned int", "word_array")

class ActionMap
  attr_reader :tree
end

TREES = {}
TABLES = []

def hex_of(cp) = [cp].pack("U").unpack1("H*").upcase
def bytes_of(hex) = [hex].pack("H*").bytes

# GB18030's four-byte codes, read as one number. Consecutive codes are
# consecutive numbers, carries included.
def gb18030_linear(b) = ((b[0] * 10 + b[1]) * 126 + b[2]) * 10 + b[3]
GB18030_LINEAR_BASE = gb18030_linear([0x81, 0x30, 0x81, 0x30])

def gb18030_code(lin)
  i = lin - GB18030_LINEAR_BASE
  b3 = 0x30 + i % 10
  i /= 10
  b2 = 0x81 + i % 126
  i /= 126
  b1 = 0x30 + i % 10
  "%02X%02X%02X%02X" % [0x81 + i / 10, b1, b2, b3]
end

# [linear, codepoint, length] for the four-byte BMP area.
GB18030_RUNS = []

def gb18030_lookup(cp)
  run = GB18030_RUNS.find { |lin, c, len| cp >= c && cp < c + len }
  run && gb18030_code(run[0] + cp - run[1])
end

def gb18030_funsio_to(diff, key)
  u = ((key[0] & 0x0F) << 12) | ((key[1] & 0x3F) << 6) | (key[2] & 0x3F)
  if diff & 0x20000 != 0
    u = u + diff + 0x170000 - 1688980 + 2
    o3 = 0x30 + u % 10
    u /= 10
    u += 0x32
    o2 = 0x81 + u % 126
    u /= 126
    u += 1
    o1 = 0x30 + u % 10
    u /= 10
    "%02X%02X%02X%02X" % [0x81 + u, o1, o2, o3]
  else
    u += diff - 24055
    "%02X%02X" % [u / 256, u % 256]
  end
end

def hangul_nfd(cp)
  s = cp - 0xAC00
  l = 0x1100 + s / 588
  v = 0x1161 + (s % 588) / 28
  t = 0x11A7 + s % 28
  [l, v, *(t == 0x11A7 ? [] : [t])].map { hex_of(_1) }.join
end

REWRITE = {
  "from_GB18030" => ->(h) {
    lin_cp = []
    h.to_h do |k, v|
      next [k, v] unless v.is_a?(String) && v =~ /\Afunsio\((\d+)\)\z/
      diff = $1.to_i
      b = bytes_of(k)
      if b.size == 2
        [k, hex_of(b[0] * 256 + b[1] + 24055 - diff)]
      else
        lin = gb18030_linear(b)
        lin_cp << [lin, lin - diff - 0x170000]
        [k, :func_so]
      end
    end.tap do
      lin_cp.sort.each do |lin, cp|
        last = GB18030_RUNS.last
        if last && last[0] + last[2] == lin && last[1] + last[2] == cp
          last[2] += 1
        else
          GB18030_RUNS << [lin, cp, 1]
        end
      end
    end
  },
  "to_GB18030" => ->(h) {
    h.to_h do |k, v|
      next [k, v] unless v.is_a?(String) && v =~ /\Afunsio\((\d+)\)\z/
      out = gb18030_funsio_to($1.to_i, bytes_of(k))
      if out.size == 8
        cp = [k].pack("H*").force_encoding("UTF-8").ord
        raise "GB18030 runs disagree at U+%04X" % cp unless gb18030_lookup(cp) == out
        [k, :func_so]
      else
        [k, out]
      end
    end
  },
  "to_UTF8_MAC" => ->(h) {
    h.to_h do |k, v|
      next [k, v] unless k =~ /\A\h+\z/ && v.is_a?(String)
      cp = [k].pack("H*").force_encoding("UTF-8").ord
      [k, (cp >= 0xAC00 && cp <= 0xD7A3 && v.upcase == hangul_nfd(cp)) ? :func_so : v]
    end
  }
}

def transcode_compile_tree(name, from, map, valid_encoding)
  map = encode_utf8(map)
  h = {}
  map.each { |k, v| h[k] = v unless h[k] }
  h = REWRITE[name].call(h) if REWRITE[name]
  valid_encoding = ValidEncoding.fetch(from) if valid_encoding.equal?(UnspecifiedValidEncoding)
  am = if valid_encoding
    ActionMap.merge2(h, {valid_encoding => :undef}) { |prefix, as1, as2|
      a1 = as1.empty? ? nil : ActionMap.unambiguous_action(as1)
      a2 = as2.empty? ? nil : ActionMap.unambiguous_action(as2)
      raise "invalid mapping: #{prefix}" unless a2
      a1 || a2
    }
  else
    ActionMap.parse(h)
  end
  TREES[name] = {tree: am.tree, from: from, valid: valid_encoding}
  [name, am.max_input_length]
end

def transcode_tblgen(from, to, map, valid_encoding = UnspecifiedValidEncoding,
  ascii_compatibility = "asciicompat_converter")
  map, tree_name, _, max_input = transcode_tbl_only(from, to, map, valid_encoding)
  max_output = map.map { |k, v| (String === v) ? v.length / 2 : 1 }.max
  TABLES << {from: from, to: to, tree: tree_name, unit: UnitLength[from], file: $trans_file,
             max_input: max_input, max_output: max_output,
             compat: ascii_compatibility.sub("asciicompat_", "")}
  ""
end

def transcode_generate_node(am, name_hint = nil)
  TREES[name_hint] = {tree: am.tree}
  ""
end

def transcode_generated_code = ""
def transcode_register_code = ""

$srcdir = File.join(cruby_dir, "enc/trans")
$:.unshift $srcdir
Dir[File.join($srcdir, "*.trans")].sort.each do |path|
  $trans_file = File.basename(path, ".trans")
  src = File.read(path).force_encoding("ascii-8bit")
  erb = ERB.new(src, trim_mode: "%")
  erb.filename = path
  erb.result(binding)
end

# A word is a 4-bit tag and a 28-bit payload.
module Word
  CHILD = 0   # node index
  NOMAP = 1
  UNDEF = 2
  INVALID = 3
  ZERO = 4
  CP = 5      # emit this codepoint as UTF-8
  BYTES = 6   # (len - 1) | offset << 8, from the byte pool
  FUNII = 7
  FUNSI = 8
  FUNIO = 9
  FUNSO = 10
  FUNSIO = 11
  LOOKUP = 12 # inverted encoder: look the character up at runtime
  INLINE = 13 # len | b0 << 4 | b1 << 12 | b2 << 20, len <= 3

  def self.make(tag, payload = 0)
    raise "payload too wide: #{payload}" if payload >= (1 << 28) || payload < 0
    (payload << 4) | tag
  end
end

# Leaf u16 values in a `cps` node: a BMP codepoint, one of these, or 0xD800 + i
# for the node's i-th extended word.
U16_NOMAP = 0xDFFD
U16_UNDEF = 0xDFFE
U16_INVALID = 0xDFFF
U16_EXT_MAX = 0xDFFD - 0xD800

KIND_WORDS = 0
KIND_CPS = 1    # u16 row: codepoints
KIND_LINEAR = 2 # codepoint `data` + i
KIND_NODES = 3  # u16 row: child node indices
KIND_UNIFORM = 4 # every entry is word `data`

def utf8_char(hex)
  s = [hex].pack("H*").force_encoding("UTF-8")
  (s.valid_encoding? && s.length == 1) ? s.ord : nil
end

class Blob
  attr_reader :names

  def initialize
    @nodes = []
    @node_memo = {}
    @u16 = []
    @u16_memo = {}
    @u16_index = Hash.new { |h, k| h[k] = [] }
    @words = []
    @bytes = "".b
    @bytes_memo = {}
    @names = {}
    @tree_memo = {}.compare_by_identity
    @exc = []
    @runs = []
  end

  def output_word(hex)
    hex = hex.upcase
    if (cp = utf8_char(hex))
      Word.make(Word::CP, cp)
    elsif hex.size <= 6
      bytes = bytes_of(hex)
      payload = bytes.size
      bytes.each_with_index { |b, i| payload |= b << (4 + 8 * i) }
      Word.make(Word::INLINE, payload)
    else
      raw = [hex].pack("H*")
      raise "output too long" if raw.bytesize > 256
      off = (@bytes_memo[raw] ||= (@bytes << raw; @bytes.bytesize - raw.bytesize))
      Word.make(Word::BYTES, (raw.bytesize - 1) | (off << 8))
    end
  end

  def leaf_word(value)
    case value
    when :nomap, :nomap0 then Word.make(Word::NOMAP)
    when :undef then Word.make(Word::UNDEF)
    when :invalid then Word.make(Word::INVALID)
    when :func_ii then Word.make(Word::FUNII)
    when :func_si then Word.make(Word::FUNSI)
    when :func_io then Word.make(Word::FUNIO)
    when :func_so then Word.make(Word::FUNSO)
    when :lookup then Word.make(Word::LOOKUP)
    when /\Afunsio\((\d+)\)\z/ then Word.make(Word::FUNSIO, $1.to_i)
    when /\A(?:\h\h)+\z/ then output_word(value)
    else raise "unexpected action #{value.inspect}"
    end
  end

  # Subtree names follow transcode-tblgen.rb's, which hand-written transcoders refer to.
  def tree_word(tree, name)
    return leaf_word(tree.value) if tree.is_a?(Action)
    if (w = @tree_memo[tree])
      @names[name] ||= w if name
      return w
    end
    lo = tree.empty? ? 0 : tree.first.byte_min
    hi = tree.empty? ? 0 : tree.last.byte_max
    entries = Array.new(hi - lo + 1, Word.make(Word::INVALID))
    tree.each do |br|
      child = br.child_tree
      w = if child.is_a?(Action)
        leaf_word(child.value)
      else
        range = (br.byte_min == br.byte_max) ? "%02X" % br.byte_min : "%02Xto%02X" % [br.byte_min, br.byte_max]
        tree_word(child, name && "#{name}_#{range}")
      end
      (br.byte_min..br.byte_max).each { |b| entries[b - lo] = w }
    end
    w = node_word(lo, hi, entries)
    @tree_memo[tree] = w
    @names[name] ||= w if name
    w
  end

  def u16_of(word)
    case word & 0xF
    when Word::NOMAP then U16_NOMAP
    when Word::UNDEF then U16_UNDEF
    when Word::INVALID then U16_INVALID
    when Word::CP
      cp = word >> 4
      (cp < 0xD800 || (cp >= 0xE000 && cp <= 0xFFFF)) ? cp : nil
    end
  end

  def node_word(lo, hi, entries)
    key = [lo, hi, entries]
    if (idx = @node_memo[key])
      return Word.make(Word::CHILD, idx)
    end
    n = entries.size
    if entries.uniq.size == 1 && entries[0] < (1 << 22)
      node = [lo, hi, KIND_UNIFORM, entries[0], 0]
    elsif n >= 2 && entries.all? { |e| e & 0xF == Word::CP } &&
        entries.each_with_index.all? { |e, i| (e >> 4) == (entries[0] >> 4) + i }
      node = [lo, hi, KIND_LINEAR, entries[0] >> 4, 0]
    else
      cps = entries.map { |e| u16_of(e) }
      nodes = entries.map do |e|
        if e & 0xF == Word::CHILD
          ((e >> 4) < 0xD800) ? e >> 4 : nil
        elsif e & 0xF != Word::CP
          u16_of(e)
        end
      end
      kind, row = (cps.count(nil) <= nodes.count(nil)) ? [KIND_CPS, cps] : [KIND_NODES, nodes]
      ext = entries.each_index.reject { |i| row[i] }
      if ext.size <= U16_EXT_MAX && 2 * n + 4 * ext.size < 4 * n
        ext.each_with_index { |i, k| row[i] = 0xD800 + k }
        ext_off = @words.size
        @words.concat(ext.map { |i| entries[i] })
        node = [lo, hi, kind, u16_row(row), ext.empty? ? 0 : ext_off]
      else
        off = @words.size
        @words.concat(entries)
        node = [lo, hi, KIND_WORDS, off, 0]
      end
    end
    idx = @nodes.size
    @nodes << node
    @node_memo[key] = idx
    Word.make(Word::CHILD, idx)
  end

  # A row already in the pool, even inside a longer one, is reused.
  def u16_row(row)
    @u16_memo[row] ||= begin
      found = nil
      if row.size >= 4
        @u16_index[row[0, 4]].each do |p|
          if @u16[p, row.size] == row
            found = p
            break
          end
        end
      end
      found || begin
        off = @u16.size
        @u16.concat(row)
        ([off - 3, 0].max..@u16.size - 4).each { |p| @u16_index[@u16[p, 4]] << p }
        off
      end
    end
  end

  # Each entry covers at most 2048 codepoints, so a long range takes several.
  def add_exceptions(list)
    off = @exc.size
    list.each do |lo, hi, w|
      while lo <= hi
        top = [hi, lo + 2047].min
        @exc << [lo, top, w]
        lo = top + 1
      end
    end
    [off, @exc.size - off]
  end

  def add_runs(runs)
    off = @runs.size
    @runs.concat(runs)
    [off, runs.size]
  end

  def sizes
    {nodes: @nodes.size * 8, u16: @u16.size * 2, words: @words.size * 4, exc: @exc.size * 8,
     runs: @runs.size * 12, bytes: @bytes.bytesize}
  end

  def pack
    out = "".b
    sections = {}
    align = -> { out << "\0" * ((8 - out.bytesize % 8) % 8) }
    sections[:nodes] = out.bytesize
    @nodes.each do |lo, hi, kind, data, ext|
      raise "node field overflow" if data >= (1 << 22) || ext >= (1 << 23)
      out << [lo | (hi << 8) | (kind << 16) | (data << 19) | (ext << 41)].pack("Q<")
    end
    sections[:u16] = out.bytesize
    out << @u16.pack("v*")
    align.call
    sections[:words] = out.bytesize
    out << @words.pack("V*")
    sections[:exc] = out.bytesize
    @exc.each { |lo, hi, w| out << [lo | ((hi - lo) << 21), w].pack("V2") }
    sections[:runs] = out.bytesize
    @runs.each { |a, b, c| out << [a, b, c].pack("V3") }
    sections[:bytes] = out.bytesize
    out << @bytes
    align.call
    counts = {nodes: @nodes.size, u16: @u16.size, words: @words.size, exc: @exc.size, runs: @runs.size, bytes: @bytes.bytesize}
    [out, sections, counts]
  end
end

# Leaves of a trie as [key prefix, last byte range, action], in key order.
def each_leaf(tree, prefix = [], &blk)
  tree.each do |br|
    child = br.child_tree
    if child.is_a?(Action)
      yield prefix, br.byte_min, br.byte_max, child.value
    else
      (br.byte_min..br.byte_max).each { |b| each_leaf(child, prefix + [b], &blk) }
    end
  end
end

def utf8_cp(bytes) = bytes.pack("C*").force_encoding("UTF-8").ord

UTF8_LOOKUP_MAP = {
  "{00-7f}" => :nomap,
  "{c2-df}{80-bf}" => :lookup,
  "e0{a0-bf}{80-bf}" => :lookup,
  "{e1-ec}{80-bf}{80-bf}" => :lookup,
  "ed{80-9f}{80-bf}" => :lookup,
  "{ee-ef}{80-bf}{80-bf}" => :lookup,
  "f0{90-bf}{80-bf}{80-bf}" => :lookup,
  "{f1-f3}{80-bf}{80-bf}{80-bf}" => :lookup,
  "f4{80-8f}{80-bf}{80-bf}" => :lookup
}

# The decoder whose inverse could stand in for encoder `name`.
def decoder_for(name)
  dec = case name
  when /\Ato_(.+)\z/ then "from_#{$1}"
  when /\Afrom_(.+?)_to_(.+)\z/ then "from_#{$2}_to_#{$1}"
  end
  t = dec && TREES[dec]
  (t && t[:from] && t[:valid] != ValidEncoding["UTF-8"]) ? dec : nil
end

# How encoder `enc_name` differs from the inverse of decoder `dec_name`, as
# [exceptions, tie_last], or nil when it can't be expressed that way.
# Exceptions are [cp_lo, cp_hi, action] in codepoint order.
def inverse_plan(enc_name, dec_name)
  enc = TREES[enc_name]
  return nil unless enc[:valid] == ValidEncoding["UTF-8"]

  ranges = []
  each_leaf(enc[:tree]) do |prefix, lo, hi, action|
    if prefix.empty?
      return nil unless hi < 0x80 && action == :nomap
      next
    end
    ranges << [utf8_cp(prefix + [lo]), utf8_cp(prefix + [hi]), action.is_a?(String) ? action.upcase : action]
  end

  first = {}
  last = {}
  each_leaf(TREES[dec_name][:tree]) do |prefix, lo, hi, action|
    next unless action.is_a?(String) && (cp = utf8_char(action))
    (lo..hi).each do |b|
      hex = (prefix + [b]).map { "%02X" % _1 }.join
      first[cp] ||= hex
      last[cp] = hex
    end
  end

  best = nil
  [[first, false], [last, true]].each do |inv, tie_last|
    sorted = inv.keys.sort
    exc = []
    ranges.each do |lo, hi, action|
      if action == :undef
        i = sorted.bsearch_index { _1 >= lo }
        while i && i < sorted.size && sorted[i] <= hi
          exc << [sorted[i], sorted[i], :undef]
          i += 1
        end
      elsif action.is_a?(String)
        (lo..hi).each { |cp| exc << [cp, cp, action] if inv[cp] != action }
      else
        exc << [lo, hi, action]
      end
    end
    exc.sort_by!(&:first)
    merged = []
    exc.each do |e|
      prev = merged.last
      if prev && prev[2].is_a?(Symbol) && prev[2] == e[2] && prev[1] + 1 == e[0]
        prev[1] = e[1]
      else
        merged << e.dup
      end
    end
    best = [merged, tie_last] if best.nil? || merged.size < best[0].size
  end
  best
end

blob = Blob.new
utf8_lookup = blob.tree_word(ActionMap.parse(UTF8_LOOKUP_MAP).tree, nil)

plans = {}
TREES.each_key do |name|
  dec = decoder_for(name) or next
  plan = inverse_plan(name, dec) or next
  plans[name] = [dec, *plan]
end

def leaf_count(tree) = tree.is_a?(Action) ? 1 : tree.sum { |br| (br.byte_max - br.byte_min + 1) * leaf_count(br.child_tree) }

# Largest first, so a subset table's rows turn up inside its superset's.
named = {}
per_tree = {}
TREES.sort_by { |name, t| -leaf_count(t[:tree]) }.each do |name, t|
  next if plans[name]
  before = blob.sizes.values.sum
  named[name] = blob.tree_word(t[:tree], name)
  per_tree[name] = blob.sizes.values.sum - before
end

inverse_index = {}
inverse_list = []
plans.each do |name, (dec, exc, tie_last)|
  words = exc.map do |lo, hi, action|
    [lo, hi, action.is_a?(String) ? blob.output_word(action) : blob.leaf_word(action)]
  end
  off, len = blob.add_exceptions(words)
  inverse_index[name] = inverse_list.size
  inverse_list << {name: name, decoder: named.fetch(dec), tie_last: tie_last, exc: off, exc_len: len}
end

gb_runs_off, gb_runs_len = blob.add_runs(GB18030_RUNS)

bin, sections, counts = blob.pack
File.binwrite(File.join(out_dir, "transcode.bin"), bin)

zig = +<<~ZIG
  //! Generated by tool/gentrans/main.rb. Do not edit.

  pub const blob = @embedFile("transcode.bin");

  pub const nodes_offset = #{sections[:nodes]};
  pub const nodes_len = #{counts[:nodes]};
  pub const u16_offset = #{sections[:u16]};
  pub const u16_len = #{counts[:u16]};
  pub const words_offset = #{sections[:words]};
  pub const words_len = #{counts[:words]};
  pub const exc_offset = #{sections[:exc]};
  pub const exc_len = #{counts[:exc]};
  pub const runs_offset = #{sections[:runs]};
  pub const runs_len = #{counts[:runs]};
  pub const bytes_offset = #{sections[:bytes]};
  pub const bytes_len = #{counts[:bytes]};

  /// GB18030's four-byte BMP area: `gb18030_runs_len` runs of
  /// `{ linear, codepoint, length }` from `gb18030_runs_start`.
  pub const gb18030_runs_start = #{gb_runs_off};
  pub const gb18030_runs_len = #{gb_runs_len};
  pub const gb18030_linear_base = #{GB18030_LINEAR_BASE};

  pub const Compat = enum { converter, decoder, encoder };

  /// A transcoder that is just a table.
  pub const Table = struct {
      src: []const u8,
      dst: []const u8,
      /// The tree name, for attaching hand-written functions.
      name: []const u8,
      /// The enc/trans file it comes from, which fixes its place in the
      /// registration order.
      file: []const u8,
      /// Whether the trie has function leaves the table alone can't serve.
      needs_funcs: bool,
      root: u32,
      inverse: ?u16,
      unit: u8,
      max_input: u8,
      max_output: u8,
      compat: Compat,
  };

  /// An encoder rebuilt from `decoder` at runtime. `exc_len` entries from
  /// `exc_start` override the inverse for a range of codepoints.
  pub const Inverse = struct {
      decoder: u32,
      tie_last: bool,
      exc_start: u32,
      exc_len: u32,
  };

  pub const utf8_lookup: u32 = #{utf8_lookup};

ZIG

def has_funcs(tree)
  each_leaf(tree) { |_, _, _, a| return true if a.is_a?(Symbol) && a.to_s.start_with?("func_") || a.is_a?(String) && a.start_with?("funsio") }
  false
end

zig << "pub const tables = [_]Table{\n"
TABLES.each do |t|
  inv = inverse_index[t[:tree]]
  root = inv ? utf8_lookup : named.fetch(t[:tree])
  funcs = inv ? false : has_funcs(TREES[t[:tree]][:tree])
  zig << "    .{ .src = #{t[:from].inspect}, .dst = #{t[:to].inspect}, .name = #{t[:tree].inspect}, " \
         ".file = #{t[:file].inspect}, .needs_funcs = #{funcs}, .root = #{root}, " \
         ".inverse = #{inv || "null"}, .unit = #{t[:unit]}, .max_input = #{t[:max_input]}, " \
         ".max_output = #{t[:max_output]}, .compat = .#{t[:compat]} },\n"
end
zig << "};\n\n"

zig << "pub const files = [_][]const u8{ #{Dir[File.join($srcdir, "*.trans")].sort.map { File.basename(_1, ".trans").inspect }.join(", ")} };\n\n"

zig << "pub const inverses = [_]Inverse{\n"
inverse_list.each do |i|
  zig << "    .{ .decoder = #{i[:decoder]}, .tie_last = #{i[:tie_last]}, .exc_start = #{i[:exc]}, .exc_len = #{i[:exc_len]} }, // #{i[:name]}\n"
end
zig << "};\n\n"

zig << "/// Every named trie and node, for the transcoders written by hand.\npub const trees = struct {\n"
blob.names.sort.each { |name, w| zig << "    pub const #{name}: u32 = #{w};\n" }
zig << "};\n\n"

zig << "/// Inverted encoders by tree name, for the transcoders written by hand.\npub const inverse = struct {\n"
inverse_list.each_with_index { |i, n| zig << "    pub const #{i[:name]}: u16 = #{n};\n" }
zig << "};\n"

File.write(File.join(out_dir, "transcode_data.zig"), zig)

if ENV["GENTRANS_STATS"]
  warn blob.sizes.inspect
  warn "total #{bin.bytesize} bytes, #{TABLES.size} tables, #{inverse_list.size} inverted encoders, " \
       "#{named.size} serialized tries, #{GB18030_RUNS.size} GB18030 runs"
  inverse_list.each { |i| warn "  #{i[:name]}: #{i[:exc_len]} exceptions" if i[:exc_len] > 0 }
  per_tree.sort_by { -_2 }.first(25).each { |n, sz| warn "  %-45s %7d" % [n, sz] }
end
