# The CRuby side of the encoding differential check. See tool/encdiff/dump.zig
# for what this prints and how to diff it. Takes about 90 seconds.

NAMES = %w[UTF-8 Big5 Big5-HKSCS Big5-UAO CESU-8 CP949 Emacs-Mule
           EUC-JP EUC-KR EUC-TW GB18030 GBK Shift_JIS Windows-31J
           UTF-16BE UTF-16LE UTF-32BE UTF-32LE US-ASCII ASCII-8BIT ISO-8859-1]
ALPHA = [0x00,0x30,0x39,0x3f,0x40,0x41,0x5a,0x61,0x7a,0x7e,0x7f,
         0x80,0x81,0x8e,0x8f,0x90,0x99,0x9c,0x9f,0xa0,0xa1,0xaf,
         0xb0,0xbf,0xc2,0xdf,0xe0,0xed,0xef,0xf0,0xf4,0xfc,0xfe,0xff]
FNV = 0xcbf29ce484222325
M = 1 << 64

def acc(seqs, enc)
  count = 0; h = FNV
  seqs.each do |bytes|
    s = bytes.pack("C*").force_encoding(enc)
    if s.valid_encoding? && s.length == 1
      count += 1
      bytes.each { |b| h = ((h ^ b) * 0x100000001b3) % M }
    end
  end
  [count, h]
end

NAMES.each do |name|
  [1, 2].each do |n|
    seqs = (0...(1 << (8 * n))).map { |i| (0...n).map { |k| (i >> (8 * (n - 1 - k))) & 0xff } }
    c, h = acc(seqs, name)
    puts "#{name} len#{n} full #{c} #{h.to_s(16)}"
  end
  [3, 4].each do |n|
    seqs = ALPHA.repeated_permutation(n).to_a
    c, h = acc(seqs, name)
    puts "#{name} len#{n} alpha #{c} #{h.to_s(16)}"
  end
  seqs = []
  [0xec, 0xed, 0xee].each { |b0| ALPHA.each { |b1| ALPHA.each { |b2|
    [0xec, 0xed, 0xee].each { |b3| ALPHA.each { |b4| ALPHA.each { |b5|
      seqs << [b0, b1, b2, b3, b4, b5] } } } } } }
  c, h = acc(seqs, name)
  puts "#{name} len6 pair #{c} #{h.to_s(16)}"
end
