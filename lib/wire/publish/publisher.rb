# frozen_string_literal: true

require "fileutils"

module Wire
  module Publish
    # Publishes eligible items as static files. The clock is injected
    # (`now:`) so selection is deterministic and testable.
    class Publisher
      Result = Struct.new(:output_dir, :published_ids, :skipped, keyword_init: true)

      DEFAULT_KEYS_DIR = File.expand_path("../../../keys", __dir__)

      attr_reader :output_dir, :now

      def initialize(items_root:, output_dir:, base_url:, now: Time.now,
                     keys_dir: nil, signing_key: nil, key_id: nil)
        @items_root = items_root
        @output_dir = output_dir
        @base_url = base_url
        @now = now
        @keys_dir = keys_dir
        @signing_key = signing_key
        @key_id = key_id
      end

      def call(records)
        eligible = records.select { |record| eligible?(record.item) }
        FileUtils.rm_rf(output_dir)
        FileUtils.mkdir_p(output_dir)
        publish_keys
        entries = eligible.map { |record| publish_article(record) }
        mark_superseded!(entries)
        write_index(entries)
        write_index_full(entries)
        write_feeds(entries)
        Result.new(output_dir: output_dir,
                   published_ids: eligible.map { |r| r.item.id },
                   skipped: (records - eligible).map { |r| [r.item.id, r.item.status] })
      end

      private

      def eligible?(item)
        item.eligible_at?(now)
      end

      def mark_superseded!(entries)
        entries.each do |entry|
          superseding = entries.select do |other|
            next false if other.equal?(entry)

            (other.supersedes == entry.id && (other.id != entry.id || other.version > entry.version)) ||
              (other.id == entry.id && other.version > entry.version)
          end
          next if superseding.empty?

          successor = superseding.min_by(&:version)
          entry.superseded = true
          entry.superseded_by = successor.path
        end
      end

      def publish_keys
        source = @keys_dir || (Dir.exist?(DEFAULT_KEYS_DIR) ? DEFAULT_KEYS_DIR : nil)
        return unless source && Dir.exist?(source)

        dest = File.join(output_dir, "keys")
        FileUtils.mkdir_p(dest)
        index_file = File.join(source, "index.json")
        FileUtils.cp(index_file, File.join(dest, "index.json")) if File.file?(index_file)
        Dir.glob(File.join(source, "*", "*.pub")).each do |pub_file|
          site = File.basename(File.dirname(pub_file))
          site_dir = File.join(dest, site)
          FileUtils.mkdir_p(site_dir)
          FileUtils.cp(pub_file, File.join(site_dir, File.basename(pub_file)))
        end
      end

      def publish_article(record)
        item = record.item
        dir = File.join(output_dir, "articles", UrnPath.call(item.id),
                        item.version.to_s)
        FileUtils.mkdir_p(dir)
        FileUtils.cp(record.envelope_path, File.join(dir, "item.yaml"))
        FileUtils.cp(record.body_path, File.join(dir, "body.adoc"))
        Array(item.media).each do |asset|
          src = record.media_path(asset)
          FileUtils.mkdir_p(File.dirname(File.join(dir, asset.href)))
          FileUtils.cp(src, File.join(dir, asset.href))
        end
        if @signing_key && @key_id
          Signing::Signer.new(private_key: @signing_key, key_id: @key_id, now: now)
                         .sign(dir, signer: item.origin.site)
        end
        IndexEntry.from_item(item)
      end

      def write_index(entries)
        index = { "generatedAt" => now.iso8601,
                  "articles" => JSON.parse(entries.map(&:to_json).join(",").then { |a| "[#{a}]" }) }
        File.write(File.join(output_dir, "news.json"), JSON.pretty_generate(index))
      end

      # Full index for build-time consumers that inline article payloads
      # (www.ribose.com) instead of reading the per-article files.
      def write_index_full(entries)
        articles = entries.map do |entry|
          item = load_entry_item(entry)
          body = File.read(File.join(output_dir, entry.path, "body.adoc"))
          FullEntry.from_item(item, body,
                              superseded: entry.superseded,
                              superseded_by: entry.superseded_by).to_json
        end
        index = { "generatedAt" => now.iso8601,
                  "articles" => JSON.parse(articles.join(",").then { |a| "[#{a}]" }) }
        File.write(File.join(output_dir, "index-full.json"), JSON.pretty_generate(index))
      end

      def write_feeds(entries)
        items = entries.map { |entry| load_entry_item(entry) }
        ninjs = { "uri" => @base_url,
                  "items" => JSON.parse("[" + entries.map do |entry|
                    NinjsItem.from_item(load_entry_item(entry), @base_url,
                                        superseded: entry.superseded,
                                        superseded_by: entry.superseded_by).to_json
                  end.join(",") + "]") }
        File.write(File.join(output_dir, "feed.json"), JSON.pretty_generate(ninjs))
        File.write(File.join(output_dir, "feed.xml"),
                   AtomFeed.render(title: "Ribose News", id: "#{@base_url}/feed.xml",
                                   updated: now.iso8601, entries: entries))
        File.write(File.join(output_dir, "newsml.xml"),
                   NewsmlMessage.render(items: items, generated_at: now))
      end

      def load_entry_item(entry)
        @item_cache ||= {}
        @item_cache[entry.path] ||= Models::NewsItem.from_yaml(
          File.read(File.join(output_dir, entry.path, "item.yaml"))
        )
      end
    end
  end
end
