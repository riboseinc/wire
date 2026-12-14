# frozen_string_literal: true

module Wire
  module Validation
    # Cross-record version chain invariants:
    # - No duplicate (id, version) pairs across the repository
    # - Any supersedes reference must resolve to an earlier version (version < item.version)
    class VersionChainCheck < Check
      def id = "version_chain"

      def violations(_record, _context) = []

      def collection_violations(records, _context)
        out = []

        records.group_by { |r| [r.item.id, r.item.version] }.each do |(item_id, version), group|
          next if group.size <= 1

          out << add(item_id, "duplicate (id, version) pair: (#{item_id}, v#{version})")
        end

        records.each do |record|
          item = record.item
          next if item.supersedes.nil? || item.supersedes.to_s.empty?

          has_earlier = records.any? do |candidate|
            candidate.item.id == item.supersedes &&
              candidate.item.version.to_i < item.version.to_i
          end

          unless has_earlier
            out << add(
              item.id,
              "supersedes #{item.supersedes.inspect} has no earlier version (version < #{item.version}) in repository"
            )
          end
        end

        out
      end
    end
  end
end
