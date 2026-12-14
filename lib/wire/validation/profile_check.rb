# frozen_string_literal: true

module Wire
  module Validation
    # Profile conformance check against profiles/news.yaml:
    # - Rejects excluded constructs (AmendBlock, NewContentBlock, ReferenceToVariable)
    # - Enforces BasicSection.blocks: "1..*" (no empty sections or empty body)
    # - Enforces register.permit (only permitted named block attributes)
    class ProfileCheck < Check
      DEFAULT_PROFILE_PATH = File.expand_path("../../../profiles/news.yaml", __dir__)

      EXCLUDED_PATTERNS = {
        "AmendBlock" => [
          /^\s*\[amend(?:[\s,\]]|$)/i,
          /^\s*amend::/i
        ].freeze,
        "NewContentBlock" => [
          /^\s*\[new[_-]content(?:[\s,\]]|$)/i,
          /^\s*new[_-]content::/i
        ].freeze,
        "ReferenceToVariable" => [
          /^\s*(?:var|variable|reference_to_variable)::/i,
          /^\s*\[(?:var|variable|reference_to_variable)(?:[\s,\]]|$)/i
        ].freeze
      }.freeze

      def self.load_profile(path = DEFAULT_PROFILE_PATH)
        require "yaml"
        YAML.load_file(path).freeze
      end

      def id = "profile"

      def violations(record, context)
        return [] unless record.body_path && File.exist?(record.body_path)

        profile = context&.profile || self.class.load_profile
        lines = strip_comments(File.read(record.body_path))
        item_id = record.item.id
        out = []

        if lines.all? { |l| l.strip.empty? }
          out << add(item_id, "body source is empty (profile #{profile['profile']} requires content)")
          return out
        end

        check_excluded(lines, profile, item_id, out)
        check_sections(lines, profile, item_id, out)
        check_register_attributes(lines, profile, item_id, out)
        out
      end

      private

      def strip_comments(content)
        in_block_comment = false
        in_verbatim_block = nil
        content.lines.each_with_object([]) do |line, kept|
          stripped = line.strip
          if in_verbatim_block
            in_verbatim_block = nil if stripped == in_verbatim_block
            next
          end
          if stripped == "////"
            in_block_comment = !in_block_comment
            next
          end
          next if in_block_comment
          next if line.match?(/^\s*\/\/(?!\/)/)

          if stripped == "----" || stripped == "...."
            in_verbatim_block = stripped
            kept << line
            next
          end

          kept << line
        end
      end

      def check_excluded(lines, profile, item_id, out)
        Array(profile["exclude"]).each do |construct|
          patterns = EXCLUDED_PATTERNS.fetch(construct) { [/\b#{Regexp.escape(construct)}\b/] }
          if lines.any? { |line| patterns.any? { |pat| line.match?(pat) } }
            out << add(item_id, "excluded construct #{construct} is not permitted by profile #{profile['profile']}")
          end
        end
      end

      def check_sections(lines, profile, item_id, out)
        return unless profile.dig("constrain", "BasicSection.blocks") == "1..*"

        current_section = nil
        has_content = false

        lines.each do |line|
          stripped = line.strip
          next if stripped.empty?

          if stripped.match?(/^={2,6}\s+\S/)
            if current_section && !has_content
              out << add(item_id, "section #{current_section.inspect} must contain at least one content block")
            end
            current_section = stripped
            has_content = false
          elsif current_section
            has_content = true unless stripped.match?(/^:[a-zA-Z0-9_-]+:/) || stripped.match?(/^\[[^\]]*\]$/)
          end
        end

        if current_section && !has_content
          out << add(item_id, "section #{current_section.inspect} must contain at least one content block")
        end
      end

      def check_register_attributes(lines, profile, item_id, out)
        permitted = Array(profile.dig("register", "permit")).map(&:to_s)
        return if permitted.empty?

        lines.each do |line|
          match = line.match(/^\s*\[([^\]]+)\]\s*$/)
          next unless match

          split_attributes(match[1]).each do |segment|
            next unless (key_match = segment.match(/^\s*([a-zA-Z_][a-zA-Z0-9_-]*)\s*=/))

            key = key_match[1]
            next if permitted.include?(key)

            out << add(item_id, "register attribute #{key.inspect} is not permitted (allowed: #{permitted.join(', ')})")
          end
        end
      end

      def split_attributes(attr_list)
        segments = []
        current = +""
        quote = nil

        attr_list.each_char do |ch|
          if quote
            quote = nil if ch == quote
            current << ch
          elsif ch == '"' || ch == "'"
            quote = ch
            current << ch
          elsif ch == ","
            segments << current
            current = +""
          else
            current << ch
          end
        end
        segments << current unless current.empty?
        segments
      end
    end
  end
end
