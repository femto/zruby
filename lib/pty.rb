# frozen_string_literal: true

require "etc"

module PTY
  class ChildExited < RuntimeError
    def initialize(message = nil, status = nil)
      super(message)
      @status = status
    end

    attr_reader :status
  end

  def self.open
    master_fd, slave_fd, path = ZRuby::PTY.open(true)
    master = IO.new(master_fd, "r+", path: "masterpty:#{path}")
    slave = File.new(slave_fd, "r+", path: path)
    master.sync = slave.sync = true
    pair = [master, slave]
    return pair unless block_given?

    begin
      yield pair
    ensure
      master.close
      slave.close
    end
  end

  module_function

  def spawn(*command, **options)
    command = [PTY.__send__(:default_shell)] if command.empty?
    master_fd, slave_fd, path = ZRuby::PTY.open(false)
    reader = File.new(master_fd, "r", path: path)
    slave = File.new(slave_fd, "r+", path: path)
    begin
      pid = ZRuby::PTY.spawn(command, options, slave)
      copy = reader.dup
      copy.autoclose = false
      writer = File.new(copy.fileno, "w", path: path)
      writer.sync = true
    ensure
      slave.close
      reader.close unless writer
    end
    result = [reader, writer, pid]
    return result unless block_given?

    begin
      yield result
    ensure
      begin
        # Don't leave a zombie if it's done, but leave it to the caller if it isn't.
        Process.wait(pid, Process::WNOHANG)
      rescue Errno::ECHILD
      end
    end
    nil
  end

  def getpty(...) = PTY.spawn(...)

  def self.check(pid, raise = false)
    begin
      _, status = Process.wait2(pid, Process::WNOHANG | Process::WUNTRACED)
    rescue Errno::ECHILD
      return nil
    end
    return status if status.nil? || !raise

    state = status.stopped? ? "stopped" : "exited"
    Kernel.raise ChildExited.new("pty - #{state}: #{status.pid}", status)
  end

  def self.default_shell
    ENV["SHELL"] || Etc.getpwuid(Process.uid)&.shell || "/bin/sh"
  end
  private_class_method :default_shell
end
