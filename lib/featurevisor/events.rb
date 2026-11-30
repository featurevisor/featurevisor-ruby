# frozen_string_literal: true

require "json"

module Featurevisor
  # Events module for generating event parameters
  module Events
    # Get parameters for sticky set event
    # @param previous_sticky [Hash] Previous sticky features
    # @param new_sticky [Hash] New sticky features
    # @param replace [Boolean] Whether features were replaced
    # @return [Hash] Event parameters
    def self.get_params_for_sticky_features_set_event(previous_sticky = {}, new_sticky = {}, replace = false)
      keys_before = previous_sticky.keys
      keys_after = new_sticky.keys

      all_keys = (keys_before + keys_after).uniq

      {
        features: all_keys,
        replaced: replace
      }
    end

    def self.get_params_for_sticky_variables_set_event(previous_sticky = {}, new_sticky = {}, replace = false)
      {
        variables: (previous_sticky.keys + new_sticky.keys).uniq,
        replaced: replace
      }
    end

    # Get parameters for datafile set event
    # @param previous_reader [InstanceEvaluationDataProvider] Previous datafile
    # @param new_reader [InstanceEvaluationDataProvider] New datafile
    # @return [Hash] Event parameters
    def self.get_params_for_datafile_set_event(previous_reader, new_reader, replace = false, incoming = nil)
      previous_revision = previous_reader.get_revision
      previous_feature_keys = previous_reader.get_feature_keys

      new_revision = new_reader.get_revision
      new_feature_keys = new_reader.get_feature_keys
      previous_variable_keys = previous_reader.get_variable_keys
      new_variable_keys = new_reader.get_variable_keys

      if previous_feature_keys.empty? && previous_variable_keys.empty? && previous_reader.get_segment_keys.empty?
        return {
          revision: new_revision,
          previousRevision: previous_revision,
          revisionChanged: previous_revision != new_revision,
          features: new_feature_keys,
          variables: new_variable_keys,
          segments: new_reader.get_segment_keys,
          replaced: replace
        }
      end

      # results
      removed_features = []
      changed_features = []
      added_features = []

      # checking against existing datafile
      previous_feature_keys.each do |previous_feature_key|
        if !new_reader.features.key?(previous_feature_key)
          # feature was removed in new datafile
          removed_features << previous_feature_key
          next
        end

        # feature exists in both datafiles, check if it was changed
        previous_feature = previous_reader.features[previous_feature_key]
        new_feature = new_reader.features[previous_feature_key]

        if previous_feature && new_feature &&
           (previous_feature[:hash].nil? || previous_feature[:hash].empty? ||
             new_feature[:hash].nil? || new_feature[:hash].empty? ||
             previous_feature[:hash] != new_feature[:hash])
          # feature was changed in new datafile
          changed_features << previous_feature_key
        end
      end

      # checking against new datafile
      new_feature_keys.each do |new_feature_key|
        if !previous_reader.features.key?(new_feature_key)
          # feature was added in new datafile
          added_features << new_feature_key
        end
      end

      # combine all affected feature keys
      all_affected_features = (removed_features + changed_features + added_features).uniq
      all_affected_variables = (previous_variable_keys + new_variable_keys).uniq.select do |key|
        previous = previous_reader.variables[key]
        current = new_reader.variables[key]
        previous.nil? || current.nil? ||
          previous[:hash].nil? || previous[:hash].empty? || current[:hash].nil? || current[:hash].empty? ||
          previous[:hash] != current[:hash]
      end


      new_datafile = new_reader.get_datafile
      changed_segments = (previous_reader.get_segment_keys + new_reader.get_segment_keys).uniq.select do |key|
        previous = previous_reader.segments[key]
        current = new_reader.segments[key]
        !previous.equal?(current) && previous != current
      end
      index = previous_reader.dependency_index || Dependencies.create_index(previous_reader.get_datafile)
      if replace || incoming.nil?
        incoming = Dependencies::COLLECTIONS.to_h do |name, _|
          [name, (previous_reader.public_send(name).keys + new_datafile[name].keys).uniq.to_h { |key| [key, true] }]
        end
      end
      Dependencies.add_changes(all_affected_features, all_affected_variables, changed_segments,
                               index)
      index.update(new_datafile, incoming, previous_reader.get_datafile)
      index.reorder(new_datafile) if replace
      Dependencies.add_changes(all_affected_features, all_affected_variables, changed_segments,
                               index)
      new_reader.dependency_index = index

      {
        revision: new_revision,
        previousRevision: previous_revision,
        revisionChanged: previous_revision != new_revision,
        features: all_affected_features,
        variables: all_affected_variables,
        # The dependency changes add features and variables only, so these are the changed definitions.
        segments: changed_segments,
        replaced: replace
      }
    end

    # How deep two context values are compared. A value nested deeper, such as
    # one that contains itself, counts as changed.
    ATTRIBUTE_VALUE_DEPTH = 64

    # The top level keys whose values differ between two contexts, compared by
    # value. A merge can change only the keys it carries, given as incoming, and
    # a replace any key of either context. nil is a value, so a key set to nil
    # where it was absent has changed.
    def self.get_changed_context_keys(previous, next_context, incoming = nil)
      if previous.equal?(next_context) || previous.equal?(incoming)
        # The stored context given back may have been changed in place, so every
        # key in it may have changed.
        return previous.keys + next_context.keys.reject { |key| previous.key?(key) }
      end

      if incoming
        return incoming.keys.select do |key|
          !previous.key?(key) || !same_attribute_value?(previous[key], next_context[key], 0)
        end
      end

      previous.keys.select do |key|
        !next_context.key?(key) || !same_attribute_value?(previous[key], next_context[key], 0)
      end + next_context.keys.reject { |key| previous.key?(key) }
    end

    # Whether an attribute keeps its value. Numbers compare by numeric value,
    # hashes key by key and arrays item by item. A hash or array given again as
    # the same object counts as changed, since it may have been changed in place.
    def self.same_attribute_value?(before, after, depth)
      return !(before.is_a?(Hash) || before.is_a?(Array)) if before.equal?(after)
      return false if depth > ATTRIBUTE_VALUE_DEPTH

      case before
      when Hash
        after.is_a?(Hash) && before.size == after.size &&
          before.all? { |key, value| after.key?(key) && same_attribute_value?(value, after[key], depth + 1) }
      when Array
        after.is_a?(Array) && before.size == after.size &&
          before.each_index.all? { |index| same_attribute_value?(before[index], after[index], depth + 1) }
      when Numeric
        after.is_a?(Numeric) && before == after
      else
        before.instance_of?(after.class) && before == after
      end
    end


    # The changed entries of every section in either datafile, by hash: added,
    # changed or, on replace, removed. The first datafile reports every entry.
    def self.get_changed_sections(previous_reader, new_reader)
      names = (previous_reader.sections.select { |_, value| value.is_a?(Hash) }.keys +
               new_reader.sections.select { |_, value| value.is_a?(Hash) }.keys).uniq
      names.each_with_object({}) do |name, sections|
        before = previous_reader.get_section(name) || {}
        after = new_reader.get_section(name) || {}
        sections[name.to_s] = if before.empty?
                                after.keys.map(&:to_s)
                              else
                                changed = before.keys.select do |key|
                                  entry = before[key]
                                  next_entry = after[key]
                                  !after.key?(key) || !entry.is_a?(Hash) || !next_entry.is_a?(Hash) ||
                                    entry[:hash].to_s.empty? || next_entry[:hash].to_s.empty? || entry[:hash] != next_entry[:hash]
                                end
                                (changed + (after.keys - before.keys)).map(&:to_s)
                              end
      end
    end
  end
end
