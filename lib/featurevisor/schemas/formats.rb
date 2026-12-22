# frozen_string_literal: true

module Featurevisor
  module Schemas
    # What each format accepts, the text Featurevisor's own operators compare. Any other shape of text is a
    # project's own pattern.
    module Formats
      NAMES = %w[date-time date semver].freeze

      module_function

      # Whether text meets a format, which any text does for one this release does not read.
      def matches?(format, text)
        case format
        when "date-time" then !Featurevisor::Conditions.portable_timestamp(text).nil?
        # A day that exists, in the years timestamps cover.
        when "date" then text.length == 10 && !Featurevisor::Conditions.portable_timestamp("#{text}T00:00:00Z").nil?
        when "semver" then Featurevisor.valid_version?(text)
        else true
        end
      end
    end
  end
end
