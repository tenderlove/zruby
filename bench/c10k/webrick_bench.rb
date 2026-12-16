# Run with:
#   ulimit -n 32768
#   zig-out/bin/zruby run -I ../webrick/lib bench/c10k/webrick_bench.rb
#
# Compare with CRuby (macOS caps it at ~8,190 threads, so expect socket errors):
#   ruby -I ../webrick/lib bench/c10k/webrick_bench.rb
#
# Benchmark with:
#   ulimit -n 32768
#   wrk2 --timeout 10s -t4 -c10000 -d15s -R2000 -L http://127.0.0.1:19312/

require "webrick"

port = Integer(ARGV[0] || 19312)

server = WEBrick::HTTPServer.new(
  Port: port,
  BindAddress: "127.0.0.1",
  MaxClients: 10_000,
  Logger: WEBrick::Log.new(nil, WEBrick::Log::FATAL),
  AccessLog: []
)

server.mount_proc "/" do |req, res|
  res.body = "ok\n"
end

trap("INT") { server.shutdown }
puts "Listening on 127.0.0.1:#{port}"
STDOUT.flush
server.start
