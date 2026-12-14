# frozen_string_literal: true

require "open3"
require "pathname"

module Wire
  module Immutability
    Violation = Struct.new(:item_id, :version, :path, :status, :message, keyword_init: true)

    class Error < StandardError; end

    # Verifies that no already-published version in items/ has been silently
    # modified or deleted compared to a base git ref.
    class Checker
      CHANGE_LABELS = {
        "M" => "modified",
        "D" => "deleted",
        "A" => "added",
        "T" => "type-changed",
        "U" => "unmerged"
      }.freeze

      attr_reader :repo_root, :items_dir, :base_ref, :now

      def initialize(repo_root: Dir.pwd, items_dir: "items", base_ref: "origin/main", now: Time.now)
        @repo_root = File.expand_path(repo_root)
        @items_dir = normalize_items_dir(items_dir)
        @base_ref = base_ref
        @now = now
      end

      def call
        item_yaml_paths_at_base.flat_map do |yaml_path|
          item = load_item_at_base(yaml_path)
          next [] unless immutable?(item)

          dir = File.dirname(yaml_path)
          violations_for_dir(item, dir)
        end
      end

      private

      def immutable?(item)
        item.public? || item.eligible_at?(now)
      end

      def normalize_items_dir(dir)
        expanded = File.expand_path(dir, repo_root)
        rel = Pathname.new(expanded).relative_path_from(Pathname.new(repo_root)).to_s
        rel == "." ? "" : rel
      end

      def item_yaml_paths_at_base
        args = ["ls-tree", "-r", "--name-only", base_ref]
        args.push("--", items_dir) unless items_dir.empty?
        out = git!(*args)
        out.lines.map(&:chomp).select { |p| File.basename(p) == "item.yaml" }
      end

      def load_item_at_base(yaml_path)
        yaml = git!("show", "#{base_ref}:#{yaml_path}")
        Models::NewsItem.from_yaml(yaml)
      end

      def violations_for_dir(item, dir)
        violations = []

        diff_out = git!("diff", "--name-status", "--no-renames", base_ref, "--", dir)
        diff_out.lines.each do |line|
          code, path = line.chomp.split("\t", 2)
          next unless path

          kind = CHANGE_LABELS.fetch(code[0], code)
          violations << build_violation(item, path, kind)
        end

        untracked_out = git!("ls-files", "--others", "--exclude-standard", "--", dir)
        untracked_out.lines.each do |line|
          path = line.chomp
          next if path.empty?

          violations << build_violation(item, path, "added")
        end

        violations
      end

      def build_violation(item, path, change_kind)
        Violation.new(
          item_id: item.id,
          version: item.version,
          path: path,
          status: change_kind,
          message: "#{item.status} #{item.id} v#{item.version} is immutable: #{change_kind} #{path}"
        )
      end

      def git!(*args)
        stdout, stderr, status = Open3.capture3("git", "-c", "core.quotepath=false", *args, chdir: repo_root)
        raise Error, "git #{args.join(' ')} failed: #{stderr.strip}" unless status.success?

        stdout
      end
    end
  end
end
