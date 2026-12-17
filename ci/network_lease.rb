# frozen_string_literal: true

require "pathname"

module OPSd
  # The shared filesystem must support atomic mkdir across runners. A lease
  # survives a killed worker and has no expiry while cloud resources may exist.
  class NetworkLease
    def initialize(directory:, owner:)
      @directory = Pathname(directory)
      unless @directory.absolute? && @directory.directory?
        raise ArgumentError, "Test network leases require an existing absolute directory"
      end
      raise ArgumentError, "Invalid lease owner" unless owner.match?(/\A[a-f0-9]{20}\z/)

      @owner = owner
    end

    def claim(network)
      raise "Job already holds a network lease" if @marker

      slot = @directory.join("#{network}-#{network.prefix}")
      begin
        slot.mkdir(0o750)
      rescue Errno::EEXIST
        return false
      end

      @marker = slot.join(@owner)
      @marker.open("wx", 0o600) {}
      puts "Reserved #{network}/#{network.prefix} for job #{@owner}"
      true
    end

    # Only the claiming job can remove its marker. Never recursively delete a slot.
    def release!
      return unless @marker

      @marker.delete
      @marker.dirname.rmdir
      @marker = nil
    end
  end
end
