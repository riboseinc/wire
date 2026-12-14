# frozen_string_literal: true

RSpec.describe Wire::Publish::Publisher do
  let(:sample_dir) { File.expand_path("../items/2026/09/ribose-wire-format", __dir__) }
  let(:now) { Time.parse("2026-09-02T12:00:00+08:00") }

  def stage(root, status, published_at = nil)
    dir = File.join(root, "2026/09/story")
    FileUtils.mkdir_p(dir)
    item = Wire::Models::NewsItem.from_yaml(File.read(File.join(sample_dir, "item.yaml")))
    item.status = status
    item.embargo = nil
    if published_at
      item.timestamps.published = published_at
    end
    File.write(File.join(dir, "item.yaml"), item.to_yaml)
    FileUtils.cp(File.join(sample_dir, "body.adoc"), dir)
    FileUtils.cp_r(File.join(sample_dir, "media"), dir)
    Wire::ItemLoader.new(root: root).records
  end

  it "publishes a published item with all artifacts" do
    Dir.mktmpdir do |tmp|
      records = stage(tmp, "published", Time.parse("2026-09-01T09:00:00+08:00"))
      out = File.join(tmp, "publish")
      result = described_class.new(items_root: tmp, output_dir: out,
                                   base_url: "https://news.example", now: now).call(records)

      expect(result.published_ids).to eq(["urn:ribose:news:2026-09-02:ribose-wire-format"])
      index = JSON.parse(File.read(File.join(out, "news.json")))
      expect(index["articles"].first["path"]).to eq("articles/2026-09-02-ribose-wire-format/1/")
      full = JSON.parse(File.read(File.join(out, "index-full.json")))
      full_article = full["articles"].first
      expect(full_article["path"]).to eq("articles/2026-09-02-ribose-wire-format/1/")
      expect(full_article["bodyAdoc"]).not_to be_empty
      expect(full_article["headline"]).to be_a(String)
      expect(full_article["media"]).to all(include("id" => anything, "href" => anything))
      expect(File).to exist(File.join(out, "articles/2026-09-02-ribose-wire-format/1/body.adoc"))
      expect(File).to exist(File.join(out, "articles/2026-09-02-ribose-wire-format/1/media/hero.svg"))
      feed = JSON.parse(File.read(File.join(out, "feed.json")))
      expect(feed["items"].first["uri"]).to start_with("https://www.ribose.com")
      expect(File.read(File.join(out, "feed.xml"))).to include("<title>")
      newsml = Newsmlg2.parse(File.read(File.join(out, "newsml.xml")))
      expect(newsml.item).to be_a(Newsmlg2::NewsMessage)
      carried = newsml.item.item_set.items
      expect(carried.length).to eq(1)
      expect(carried.first.guid)
        .to eq("urn:ribose:news:2026-09-02:ribose-wire-format")
      expect(carried.first.content_meta.headlines.first.to_s)
        .to eq(Wire::Models::NewsItem.from_yaml(
          File.read(File.join(sample_dir, "item.yaml"))
        ).plain_headline)
    end
  end

  it "skips drafts and embargoed items deterministically" do
    Dir.mktmpdir do |tmp|
      records = stage(tmp, "scheduled")
      out = File.join(tmp, "publish")
      result = described_class.new(items_root: tmp, output_dir: out,
                                   base_url: "https://news.example", now: now).call(records)
      expect(result.published_ids).to be_empty
      expect(result.skipped).not_to be_empty
      index = JSON.parse(File.read(File.join(out, "news.json")))
      expect(index["articles"]).to be_empty
      full = JSON.parse(File.read(File.join(out, "index-full.json")))
      expect(full["articles"]).to be_empty
    end
  end

  it "never publishes draft items even with a past embargo" do
    Dir.mktmpdir do |tmp|
      dir = File.join(tmp, "2026/09/draft-story")
      FileUtils.mkdir_p(dir)
      item = Wire::Models::NewsItem.from_yaml(File.read(File.join(sample_dir, "item.yaml")))
      item.status = "draft"
      item.embargo = now - 3600
      File.write(File.join(dir, "item.yaml"), item.to_yaml)
      FileUtils.cp(File.join(sample_dir, "body.adoc"), dir)
      FileUtils.cp_r(File.join(sample_dir, "media"), dir)

      records = Wire::ItemLoader.new(root: tmp).records
      out = File.join(tmp, "publish")
      result = described_class.new(items_root: tmp, output_dir: out,
                                   base_url: "https://news.example", now: now).call(records)

      expect(result.published_ids).to be_empty
      expect(JSON.parse(File.read(File.join(out, "news.json")))["articles"]).to be_empty
    end
  end

  describe "correction and retraction lifecycle" do
    def stage_version(root, subdir:, status:, version:, supersedes: nil, headline: nil)
      dir = File.join(root, subdir)
      FileUtils.mkdir_p(dir)
      item = Wire::Models::NewsItem.from_yaml(File.read(File.join(sample_dir, "item.yaml")))
      item.status = status
      item.version = version
      item.supersedes = supersedes
      item.embargo = nil
      item.timestamps.published = Time.parse("2026-09-01T09:00:00+08:00")
      item.headline.content = headline if headline
      File.write(File.join(dir, "item.yaml"), item.to_yaml)
      FileUtils.cp(File.join(sample_dir, "body.adoc"), dir)
      FileUtils.cp_r(File.join(sample_dir, "media"), dir)
    end

    it "publishes v1 and corrected v2, marking v1 superseded across all outputs" do
      Dir.mktmpdir do |tmp|
        v1_id = "urn:ribose:news:2026-09-02:ribose-wire-format"
        stage_version(tmp, subdir: "2026/09/story-v1", status: "published", version: 1)
        stage_version(tmp, subdir: "2026/09/story-v2", status: "corrected", version: 2,
                           supersedes: v1_id, headline: "Ribose introduces an interoperable news wire format (Corrected)")

        records = Wire::ItemLoader.new(root: tmp).records
        out = File.join(tmp, "publish")
        described_class.new(items_root: tmp, output_dir: out,
                            base_url: "https://news.example", now: now).call(records)

        # news.json
        index_articles = JSON.parse(File.read(File.join(out, "news.json")))["articles"]
        v1_idx = index_articles.find { |a| a["version"] == 1 }
        v2_idx = index_articles.find { |a| a["version"] == 2 }
        expect(v1_idx["superseded"]).to be true
        expect(v1_idx["supersededBy"]).to eq("articles/2026-09-02-ribose-wire-format/2/")
        expect(v2_idx["version"]).to eq(2)
        expect(v2_idx["status"]).to eq("corrected")
        expect(v2_idx["supersedes"]).to eq(v1_id)
        expect(v2_idx["superseded"]).to be false

        # index-full.json
        full_articles = JSON.parse(File.read(File.join(out, "index-full.json")))["articles"]
        v1_full = full_articles.find { |a| a["version"] == 1 }
        v2_full = full_articles.find { |a| a["version"] == 2 }
        expect(v1_full["superseded"]).to be true
        expect(v1_full["supersededBy"]).to eq("articles/2026-09-02-ribose-wire-format/2/")
        expect(v2_full["version"]).to eq(2)
        expect(v2_full["supersedes"]).to eq(v1_id)
        expect(v2_full["superseded"]).to be false

        # feed.json (ninjs)
        feed_items = JSON.parse(File.read(File.join(out, "feed.json")))["items"]
        v1_ninjs = feed_items.find { |i| i["version"] == 1 }
        v2_ninjs = feed_items.find { |i| i["version"] == 2 }
        expect(v1_ninjs["superseded"]).to be true
        expect(v2_ninjs["version"]).to eq(2)
        expect(v2_ninjs["status"]).to eq("corrected")
        expect(v2_ninjs["supersedes"]).to eq(v1_id)
        expect(v2_ninjs["superseded"]).to be false

        # feed.xml (Atom)
        atom_xml = File.read(File.join(out, "feed.xml"))
        expect(atom_xml).to include("#v1</id>")
        expect(atom_xml).to include("#v2</id>")
        expect(atom_xml).to include('<category term="superseded"/>')
        expect(atom_xml).to include('<category term="corrected"/>')
        expect(atom_xml).to include(%(<category scheme="https://ribose.com/ns/wire/version" term="2"/>))
        expect(atom_xml).to include(%(<link rel="predecessor-version" href="#{v1_id}"/>))
      end
    end

    it "marks v1 superseded when v2 has status retracted" do
      Dir.mktmpdir do |tmp|
        v1_id = "urn:ribose:news:2026-09-02:ribose-wire-format"
        stage_version(tmp, subdir: "2026/09/story-v1", status: "published", version: 1)
        stage_version(tmp, subdir: "2026/09/story-v2", status: "retracted", version: 2,
                           supersedes: v1_id, headline: "Retracted: Ribose news wire format")

        records = Wire::ItemLoader.new(root: tmp).records
        out = File.join(tmp, "publish")
        described_class.new(items_root: tmp, output_dir: out,
                            base_url: "https://news.example", now: now).call(records)

        index_articles = JSON.parse(File.read(File.join(out, "news.json")))["articles"]
        v1_idx = index_articles.find { |a| a["version"] == 1 }
        v2_idx = index_articles.find { |a| a["version"] == 2 }
        expect(v1_idx["superseded"]).to be true
        expect(v2_idx["status"]).to eq("retracted")
        expect(v2_idx["supersedes"]).to eq(v1_id)
        expect(v2_idx["superseded"]).to be false

        feed_items = JSON.parse(File.read(File.join(out, "feed.json")))["items"]
        v1_ninjs = feed_items.find { |i| i["version"] == 1 }
        v2_ninjs = feed_items.find { |i| i["version"] == 2 }
        expect(v1_ninjs["superseded"]).to be true
        expect(v2_ninjs["status"]).to eq("retracted")
      end
    end
  end

  describe "embargo scheduling" do
    let(:embargo_time) { Time.parse("2026-09-05T10:00:00+08:00") }

    %w[scheduled published].each do |status|
      it "withholds #{status} item before embargo T and publishes at/after T across all artifacts" do
        Dir.mktmpdir do |tmp|
          dir = File.join(tmp, "2026/09/embargoed")
          FileUtils.mkdir_p(dir)
          item = Wire::Models::NewsItem.from_yaml(File.read(File.join(sample_dir, "item.yaml")))
          item.status = status
          item.embargo = embargo_time
          item.timestamps.published = embargo_time
          File.write(File.join(dir, "item.yaml"), item.to_yaml)
          FileUtils.cp(File.join(sample_dir, "body.adoc"), dir)
          FileUtils.cp_r(File.join(sample_dir, "media"), dir)

          records = Wire::ItemLoader.new(root: tmp).records
          out_before = File.join(tmp, "publish-before")
          before_result = described_class.new(items_root: tmp, output_dir: out_before,
                                              base_url: "https://news.example",
                                              now: embargo_time - 60).call(records)

          expect(before_result.published_ids).to be_empty
          expect(JSON.parse(File.read(File.join(out_before, "news.json")))["articles"]).to be_empty
          expect(JSON.parse(File.read(File.join(out_before, "index-full.json")))["articles"]).to be_empty
          expect(JSON.parse(File.read(File.join(out_before, "feed.json")))["items"]).to be_empty
          expect(File.read(File.join(out_before, "feed.xml"))).not_to include("<entry>")
          expect(Dir.exist?(File.join(out_before, "articles"))).to be false

          out_after = File.join(tmp, "publish-after")
          after_result = described_class.new(items_root: tmp, output_dir: out_after,
                                             base_url: "https://news.example",
                                             now: embargo_time + 60).call(records)

          expect(after_result.published_ids).to eq([item.id])
          expect(JSON.parse(File.read(File.join(out_after, "news.json")))["articles"].length).to eq(1)
          expect(JSON.parse(File.read(File.join(out_after, "index-full.json")))["articles"].length).to eq(1)
          expect(JSON.parse(File.read(File.join(out_after, "feed.json")))["items"].length).to eq(1)
          expect(File.read(File.join(out_after, "feed.xml"))).to include("<entry>")
          expect(File).to exist(File.join(out_after, "articles/2026-09-02-ribose-wire-format/1/body.adoc"))
        end
      end
    end
  end

  describe "define-once publication via SiteReader" do
    it "delivers distributed stories to listed sites with canonical attribution and excludes unlisted sites" do
      Dir.mktmpdir do |tmp|
        dir = File.join(tmp, "2026/09/story")
        FileUtils.mkdir_p(dir)
        item = Wire::Models::NewsItem.from_yaml(File.read(File.join(sample_dir, "item.yaml")))
        item.status = "published"
        item.embargo = nil
        item.origin.site = "ribose-com"
        item.origin.canonical = "https://www.ribose.com/news/ribose-wire-format/"
        item.distribution = %w[ribose-com metanorma-org lutaml]
        item.timestamps.published = Time.parse("2026-09-01T09:00:00+08:00")
        File.write(File.join(dir, "item.yaml"), item.to_yaml)
        FileUtils.cp(File.join(sample_dir, "body.adoc"), dir)
        FileUtils.cp_r(File.join(sample_dir, "media"), dir)

        records = Wire::ItemLoader.new(root: tmp).records
        out = File.join(tmp, "publish")
        described_class.new(items_root: tmp, output_dir: out,
                            base_url: "https://news.example", now: now).call(records)

        metanorma_articles = Wire::Publish::SiteReader.new(output_dir: out, site_id: "metanorma-org").articles
        lutaml_articles = Wire::Publish::SiteReader.new(output_dir: out, site_id: "lutaml").articles
        ribose_articles = Wire::Publish::SiteReader.new(output_dir: out, site_id: "ribose-com").articles
        fontist_articles = Wire::Publish::SiteReader.new(output_dir: out, site_id: "fontist-org").articles

        expect(metanorma_articles.length).to eq(1)
        expect(lutaml_articles.length).to eq(1)
        expect(ribose_articles.length).to eq(1)
        expect(fontist_articles).to be_empty

        expect(metanorma_articles.first.id).to eq(item.id)
        expect(metanorma_articles.first.origin_site).to eq("ribose-com")
        expect(metanorma_articles.first.canonical_url).to eq("https://www.ribose.com/news/ribose-wire-format/")
        expect(metanorma_articles.first.is_origin).to be false
        expect(metanorma_articles.first.body_adoc).not_to be_empty

        expect(lutaml_articles.first.id).to eq(item.id)
        expect(lutaml_articles.first.origin_site).to eq("ribose-com")
        expect(lutaml_articles.first.canonical_url).to eq("https://www.ribose.com/news/ribose-wire-format/")
        expect(lutaml_articles.first.is_origin).to be false

        expect(ribose_articles.first.is_origin).to be true
      end
    end
  end
end
