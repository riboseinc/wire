# frozen_string_literal: true

module Wire
  module Publish
    # One entry of the news.json index. A projection model -- its
    # serialization is a lutaml-model mapping, like every other model.
    class IndexEntry < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :version, :integer
      attribute :status, :string
      attribute :supersedes, :string
      attribute :superseded, :boolean, default: -> { false }
      attribute :superseded_by, :string
      attribute :headline, :string
      attribute :language, :string
      attribute :origin_site, :string
      attribute :canonical, :string
      attribute :distribution, :string, collection: true
      attribute :path, :string
      attribute :published, :date_time
      attribute :subjects, :string, collection: true
      attribute :topics, :string, collection: true

      json do
        map :id, to: :id
        map :version, to: :version
        map :status, to: :status
        map :supersedes, to: :supersedes
        map :superseded, to: :superseded, render_default: true
        map "supersededBy", to: :superseded_by
        map :headline, to: :headline
        map :language, to: :language
        map "originSite", to: :origin_site
        map :canonical, to: :canonical
        map :distribution, to: :distribution
        map :path, to: :path
        map :published, to: :published
        map :subjects, to: :subjects
        map :topics, to: :topics
      end

      yaml do
        map :id, to: :id
        map :version, to: :version
        map :status, to: :status
        map :supersedes, to: :supersedes
        map :superseded, to: :superseded, render_default: true
        map "supersededBy", to: :superseded_by
        map :headline, to: :headline
        map :language, to: :language
        map "originSite", to: :origin_site
        map :canonical, to: :canonical
        map :distribution, to: :distribution
        map :path, to: :path
        map :published, to: :published
        map :subjects, to: :subjects
        map :topics, to: :topics
      end

      def self.from_item(item, superseded: false, superseded_by: nil)
        new(
          id: item.id,
          version: item.version,
          status: item.status,
          supersedes: item.supersedes,
          superseded: superseded,
          superseded_by: superseded_by,
          headline: item.plain_headline,
          language: item.language,
          origin_site: item.origin.site,
          canonical: item.origin.canonical,
          distribution: Array(item.distribution),
          path: "articles/#{UrnPath.call(item.id)}/#{item.version}/",
          published: item.timestamps&.published || item.embargo || item.timestamps&.updated || item.timestamps&.created,
          subjects: Array(item.subjects),
          topics: Array(item.topics)
        )
      end
    end
  end
end
