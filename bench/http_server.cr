# An HTTP server with many keep-alive connections: 32 KiB buffers that are hardly
# used, a suspended fiber for each connection, and small garbage. All clients
# disconnect and come back once.
#
#   http_server [connections]
#
# Prints to stderr how much memory the server has at the end, and how much is left
# after one `GC.collect`. The clients run in a process of their own. Each
# connection takes a file descriptor in both (`ulimit -n`).
require "http/server"
require "json"
require "./support/bench"

WAVES    =  2
REQUESTS = 40 # per connection

def resident : Int64
  File.read("/proc/self/statm").split[1].to_i64 * LibC.sysconf(LibC::SC_PAGESIZE) // (1 << 20)
end

module Client
  # Sends one request and returns the size of the response's body.
  def self.request(socket : TCPSocket, id : Int32, buffer : Bytes) : Int32
    socket << "GET /items/#{id} HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\n\r\n"
    size = 0
    loop do
      count = socket.read(buffer + size)
      raise "connection closed" if count == 0
      size += count
      response = String.new(buffer[0, size])
      next unless body = response.index("\r\n\r\n")
      raise response.lines.first unless response.starts_with?("HTTP/1.1 200")
      length = response.match!(/Content-Length: (\d+)/i)[1].to_i
      return length if size == body + 4 + length
    end
  end

  def self.run(port : Int32, connections : Int32) : Int64
    total = 0_i64
    WAVES.times do |wave|
      results = Channel(Int64 | Exception).new
      connected = Channel(Nil).new(connections)
      start = Channel(Nil).new
      connections.times do |i|
        spawn do
          socket = TCPSocket.new("127.0.0.1", port)
          # (this process shouldn't need more memory than the server)
          socket.read_buffering = false
          socket.sync = true
          connected.send nil
          start.receive?
          buffer = Bytes.new(4096)
          sum = 0_i64
          REQUESTS.times do |j|
            sum += request(socket, wave * 1000 + i + j, buffer)
          end
          socket.close
          results.send sum
        rescue ex
          results.send ex
        end
      end
      connections.times { connected.receive }
      start.close
      connections.times do
        result = results.receive
        raise result if result.is_a?(Exception)
        total += result
      end
    end
    total
  end
end

connections = Bench.arg(500)
if port = ENV["BENCH_HTTP_PORT"]?
  puts Client.run(port.to_i, connections)
  exit
end

server = HTTP::Server.new do |context|
  id = context.request.path.lchop("/items/").to_i
  context.response.content_type = "application/json"
  # (as a string, so that the response has a Content-Length)
  context.response.print(JSON.build do |json|
    json.object do
      json.field "id", id
      json.field "items" do
        json.array do
          8.times { |i| json.object { json.field "label", "item-#{id}-#{i}"; json.field "text", "x" * (24 + i) } }
        end
      end
    end
  end)
end
address = server.bind_tcp("127.0.0.1", 0)
spawn { server.listen }

output = IO::Memory.new
status = Process.run(Process.executable_path.not_nil!, {connections.to_s},
  env: {"BENCH_HTTP_PORT" => address.port.to_s}, output: output, error: Process::Redirect::Inherit)
abort "the client failed" unless status.success?

loaded = resident
GC.collect
STDERR.puts "memory: #{loaded} MB, #{resident} MB after GC.collect"
server.close
Bench.report(output.to_s.strip)
