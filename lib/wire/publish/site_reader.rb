# frozen_string_literal: true

require "json"

module Wire
  module Publish
    # Reads published wire output for a single site, filtering by
    # distribution and attaching canonical attribution to the origin site.
    class SiteReader
      Article = Struct.new(
        :id,
        :version,
        :status,
        :headline,
        :subheadline,
        :language,
        :origin_site,
        :canonical_url,
        :is_origin,
        :path,
        :published,
        :distribution,
        :supersedes,
        :superseded,
        :superseded_by,
        :body_adoc,
        keyword_init: true
      ) do
        def origin? = is_origin
      end

      attr_reader :output_dir, :site_id

      def initialize(output_dir:, site_id:)
        @output_dir = output_dir
        @site_id = site_id
      end

      def articles
        raw_articles
          .select { |entry| distributed_to?(entry) }
          .map { |entry| build_article(entry) }
      end

      private

      def raw_articles
        full_path = File.join(output_dir, "index-full.json")
        index_path = File.join(output_dir, "news.json")
        source = File.exist?(full_path) ? full_path : index_path
        return [] unless File.exist?(source)

        JSON.parse(File.read(source)).fetch("articles", [])
      end

      def distributed_to?(entry)
        dist = Array(entry["distribution"])
        if dist.empty?
          entry["originSite"] == site_id
        else
          dist.include?(site_id)
        end
      end

      def build_article(entry)
        Article.new(
          id: entry["id"],
          version: entry["version"],
          status: entry["status"],
          headline: entry["headline"],
          subheadline: entry["subheadline"],
          language: entry["language"],
          origin_site: entry["originSite"],
          canonical_url: entry["canonical"],
          is_origin: entry["originSite"] == site_id,
          path: entry["path"],
          published: entry["published"],
          distribution: Array(entry["distribution"]),
          supersedes: entry["supersedes"],
          superseded: entry.fetch("superseded", false),
          superseded_by: entry["supersededBy"],
          body_adoc: entry["bodyAdoc"] || read_body(entry["path"])
        )
      end

      def read_body(rel_path)
        return nil unless rel_path

        body_file = File.join(output_dir, rel_path, "body.adoc")
        File.exist?(body_file) ? File.read(body_file) : nil
      end
    end
  end
end
