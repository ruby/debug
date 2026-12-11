#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'optparse'
require 'socket'
require 'timeout'

class DAPClient
  class ProtocolError < StandardError
  end

  def initialize(socket, timeout)
    @socket = socket
    @timeout = timeout
    @sequence = 0
    @events = []
  end

  def run(input)
    input.each_line.with_index(1) do |line, number|
      next if line.strip.empty?

      operation = JSON.parse(line)
      unless operation.is_a?(Hash)
        raise ArgumentError, 'expected a JSON object'
      end

      if operation.keys == ['waitEvent']
        wait_event(operation['waitEvent'])
      elsif operation.key?('request') && (operation.keys - %w[request arguments]).empty?
        request(operation)
      else
        raise ArgumentError, 'expected request or waitEvent'
      end
    rescue JSON::ParserError, ArgumentError, ProtocolError, IOError, SystemCallError => error
      raise ProtocolError, "line #{number}: #{error.message}"
    end
  end

  private

  def request(operation)
    command = operation['request']
    unless command.is_a?(String) && !command.empty? && operation.fetch('arguments', {}).is_a?(Hash)
      raise ArgumentError, 'expected a nonempty request name and an arguments object'
    end

    seq = @sequence += 1
    request = { type: 'request', seq: seq, command: command }
    request[:arguments] = operation['arguments'] if operation.key?('arguments')
    message = JSON.generate(request)
    within_timeout("response to #{command} (request_seq #{seq})") do
      @socket.write("Content-Length: #{message.bytesize}\r\n\r\n", message)
      loop do
        received = read_message
        break if received['type'] == 'response' && received['request_seq'] == seq
      end
    end
  end

  def wait_event(name)
    unless name.is_a?(String) && !name.empty?
      raise ArgumentError, 'expected a nonempty event name'
    end

    within_timeout("event #{name}") do
      loop do
        if index = @events.index(name)
          @events.delete_at(index)
          break
        end
        read_message
      end
    end
  end

  def within_timeout(description, &block)
    Timeout.timeout(@timeout, &block)
  rescue Timeout::Error
    raise ProtocolError, "timed out waiting for #{description}"
  rescue EOFError
    raise ProtocolError, "connection closed while waiting for #{description}"
  end

  def read_message
    length = nil
    loop do
      header = @socket.readline("\r\n")
      break if header == "\r\n"

      if match = /\AContent-Length: *([0-9]+)\r\n\z/i.match(header)
        raise ProtocolError, 'duplicate Content-Length header' if length

        length = Integer(match[1], 10)
      end
    end
    raise ProtocolError, 'missing Content-Length header' unless length

    body = @socket.read(length)
    raise EOFError unless body && body.bytesize == length

    message = JSON.parse(body)
    raise ProtocolError, 'expected a DAP message object' unless message.is_a?(Hash)

    $stdout.puts(JSON.generate(message))
    @events << message['event'] if message['type'] == 'event'
    message
  end
end

timeout = 5.0
options = OptionParser.new do |parser|
  parser.banner = 'Usage: ruby misc/dap-client.rb [--timeout SECONDS] UNIX_SOCKET'
  parser.separator 'Send one JSON object per line on stdin, for example'
  parser.separator '  {"request":"initialize","arguments":{"adapterID":"rdbg"}}'
  parser.separator '  {"waitEvent":"initialized"}'
  parser.separator 'Messages received while waiting are written as JSON Lines to stdout.'
  parser.separator 'EOF closes the socket after the last operation finishes.'
  parser.on('--timeout SECONDS', Float, 'Deadline for each operation (default 5)') do |value|
    unless value.finite? && value.positive?
      raise OptionParser::InvalidArgument, 'timeout must be positive and finite'
    end
    timeout = value
  end
end

begin
  options.parse!
  raise OptionParser::InvalidArgument, options.banner unless ARGV.size == 1

  $stdout.sync = true
  socket = Timeout.timeout(timeout) { UNIXSocket.new(ARGV.first) }
  DAPClient.new(socket, timeout).run($stdin)
rescue DAPClient::ProtocolError, OptionParser::ParseError, SystemCallError, IOError => error
  warn "dap-client: #{error.message}"
  exit 1
rescue Timeout::Error
  warn 'dap-client: timed out connecting to the socket'
  exit 1
ensure
  socket&.close
end
