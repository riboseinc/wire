# frozen_string_literal: true

module Wire
  module Publish
    # ninjs (IPTC News in JSON) projection of a NewsItem, for the
    # machine-readable feed consumed by outside systems.
    class NinjsItem < Lutaml::Model::Serializable
      attribute :uri, :string
      attribute :type, :string
      attribute :headline, :string
      attribute :description, :string
      attribute :language, :string
      attribute :by, :string
      attribute :version, :integer
      attribute :status, :string
      attribute :supersedes, :string
      attribute :superseded, :boolean, default: -> { false }
      attribute :superseded_by, :string
      attribute :versioncreated, :date_time
      attribute :subjectcodes, :string, collection: true

      json do
        map :uri, to: :uri
        map :type, to: :type
        map :headline, to: :headline
        map :description, to: :description
        map :language, to: :language
        map :by, to: :by
        map :version, to: :version
        map :status, to: :status
        map :supersedes, to: :supersedes
        map :superseded, to: :superseded, render_default: true
        map "supersededBy", to: :superseded_by
        map :versioncreated, to: :versioncreated
        map :subjectcodes, to: :subjectcodes
      end

      def self.from_item(item, base_url, superseded: false, superseded_by: nil)
        new(
          uri: item.origin.canonical,
          type: "text",
          headline: item.plain_headline,
          description: item.shortHeadline&.content || item.subheadline&.content || "",
          language: item.language,
          by: Array(item.authors).map(&:name).join(", "),
          version: item.version,
          status: item.status,
          supersedes: item.supersedes,
          superseded: superseded,
          superseded_by: superseded_by,
          versioncreated: item.timestamps&.updated || item.timestamps&.created,
          subjectcodes: Array(item.subjects).map { |s| "ribose:#{s}" }
        )
      end
    end
  end
end
