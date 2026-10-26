#!/bin/sh
# zruby fmt --rails-core --check over Rails: every file it lists is a false
# positive (Rails is clean under its own .rubocop.yml). Batches run under sh so a
# crash is reported instead of stopping xargs. Run on Ruby master.
D=$(cd "$(dirname "$0")" && pwd)
Z="$D/../../zig-out/bin/zruby"
OUT="${TMPDIR:-/tmp}/zruby-fmt"
mkdir -p "$OUT"
cd ~/git/rails
ruby "$D/rails_files.rb" > "$OUT/rails_all.txt"
xargs -n 40 sh -c '"$0" fmt --rails-core --check "$@"; exit 0' "$Z" < "$OUT/rails_all.txt" > "$OUT/rails_fp.txt" 2> "$OUT/rails_err.txt"
xargs -n 40 sh -c '"$0" fmt --rails-core --verify "$@"; exit 0' "$Z" < "$OUT/rails_all.txt" > "$OUT/rails_verify.txt" 2>&1
echo "files: $(wc -l < "$OUT/rails_all.txt")  changed: $(wc -l < "$OUT/rails_fp.txt")  verify failures: $(wc -l < "$OUT/rails_verify.txt")  crashes: $(grep -c panic "$OUT/rails_err.txt")"
echo "lists in $OUT"
