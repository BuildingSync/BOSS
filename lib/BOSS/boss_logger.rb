# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'logger'

module BOSS
  # module BOSSLogger
    @@BOSS_logger = Logger.new($stdout)

    # Set Logger::DEBUG for development
    @@BOSS_logger.level = Logger::DEBUG
    ##
    # Defining class variable "@@logger" to log errors, info and warning messages.
    def self.BOSS_logger
      @@BOSS_logger
    end
  # end
end

module BOSS
  # Width of the populate banners in osw_arg_populator.rb.
  BANNER_WIDTH = 85

  # A '+' banner around text, padded to BANNER_WIDTH like the populate banners.
  def self.banner(text)
    inner = " #{text} "
    left = [(BANNER_WIDTH - inner.length) / 2, 5].max
    right = [BANNER_WIDTH - left - inner.length, 5].max
    ('+' * left) + inner + ('+' * right)
  end

  # Runs the block with BOSS_logger showing only warnings and errors, for lookups whose info lines a
  # later populate block repeats. Restores the level afterwards.
  def self.quietly
    logger = self.BOSS_logger
    level = logger.level
    logger.level = [level, Logger::WARN].max
    begin
      yield
    ensure
      logger.level = level
    end
  end
end
