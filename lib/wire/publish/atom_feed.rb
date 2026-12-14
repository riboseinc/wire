# frozen_string_literal: true

module Wire
  module Publish
    # Atom 1.0 rendering of the feed. Rendering an XML document (a view
    # over models), not model serialization.
    module AtomFeed
      TEMPLATE = <<~XML
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>%<title>s</title>
          <id>%<id>s</id>
          <updated>%<updated>s</updated>
          %<entries>s
        </feed>
      XML

      ENTRY = <<~XML
        <entry>
          <title>%<title>s</title>
          <id>%<id>s</id>
          <link href="%<href>s" rel="alternate"/>
          <updated>%<updated>s</updated>
          %<metadata>s
        </entry>
      XML

      def self.render(title:, id:, updated:, entries:)
        rendered = entries.map do |e|
          format(ENTRY,
                 title: escape(e.headline),
                 id: escape("#{e.canonical}#v#{e.version}"),
                 href: escape(e.canonical),
                 updated: escape(e.published || updated),
                 metadata: entry_metadata(e))
        end.join("\n  ")
        format(TEMPLATE, title: escape(title), id: escape(id),
                         updated: updated, entries: rendered)
      end

      def self.entry_metadata(entry)
        lines = []
        lines << %(<category term="#{escape(entry.status)}"/>) if entry.status
        lines << %(<category scheme="https://ribose.com/ns/wire/version" term="#{escape(entry.version)}"/>) if entry.version
        lines << %(<category term="superseded"/>) if entry.superseded
        lines << %(<link rel="predecessor-version" href="#{escape(entry.supersedes)}"/>) if entry.supersedes
        lines << %(<link rel="successor-version" href="#{escape(entry.superseded_by)}"/>) if entry.superseded_by
        lines.join("\n    ")
      end

      def self.escape(text)
        text.to_s
            .gsub("&", "&amp;")
            .gsub("<", "&lt;")
            .gsub(">", "&gt;")
            .gsub('"', "&quot;")
            .gsub("'", "&apos;")
      end
    end
  end
end
