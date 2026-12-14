#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative "../lib/wire"

Wire::CLI.run(["verify-all", *ARGV])
