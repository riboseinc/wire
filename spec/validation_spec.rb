# frozen_string_literal: true

RSpec.describe Wire::Validation::Runner do
  subject(:runner) { described_class.build }

  let(:sample_dir) { File.expand_path("../items/2026/09/ribose-wire-format", __dir__) }
  let(:sample_yaml) { File.read(File.join(sample_dir, "item.yaml")) }

  def stage(root, item, subdir: "2026/09/story", body: nil)
    dir = File.join(root, subdir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "item.yaml"), item.to_yaml)
    if body
      File.write(File.join(dir, "body.adoc"), body)
    else
      FileUtils.cp(File.join(sample_dir, "body.adoc"), dir)
    end
    FileUtils.cp_r(File.join(sample_dir, "media"), dir)
    Wire::ItemLoader.new(root: root).records
  end

  def prepared
    Wire::Models::NewsItem.from_yaml(sample_yaml)
  end

  it "accepts the shipped sample as-is" do
    records = Wire::ItemLoader.new(root: File.expand_path("../items", __dir__)).records
    expect(runner.run(records)).to be_empty
  end

  it "flags unknown vocabulary values" do
    item = prepared
    item.status = "weird"
    Dir.mktmpdir do |tmp|
      checks = runner.run(stage(tmp, item)).map(&:check)
      expect(checks).to include("vocabulary")
    end
  end

  it "flags missing alt text on content media" do
    item = prepared
    item.media.first.altText = nil
    Dir.mktmpdir do |tmp|
      messages = runner.run(stage(tmp, item)).map(&:message)
      expect(messages.join("\n")).to include("altText")
    end
  end

  it "flags unknown origin site" do
    item = prepared
    item.origin.site = "not-a-site"
    Dir.mktmpdir do |tmp|
      messages = runner.run(stage(tmp, item)).map(&:message)
      expect(messages.join("\n")).to include("not in sites registry")
    end
  end

  it "flags corrected items without supersedes" do
    item = prepared
    item.status = "corrected"
    item.timestamps.published = Time.parse("2026-09-01T09:00:00+08:00")
    Dir.mktmpdir do |tmp|
      messages = runner.run(stage(tmp, item)).map(&:message)
      expect(messages.join("\n")).to include("supersedes")
    end
  end

  describe "ProfileCheck" do
    it "passes on a valid AsciiDoc body with standard constructs and permitted register keys" do
      body = <<~ADOC
        = Valid Story
        :author: Ribose

        [id="intro", class="lead", lang="en"]
        Opening paragraph.

        == Details

        [NOTE]
        Standard note block.

        [source,ruby]
        puts "hello"

        image::media/hero.jpg[alt="hero", width=800]
      ADOC

      Dir.mktmpdir do |tmp|
        violations = runner.run(stage(tmp, prepared, body: body))
        expect(violations.select { |v| v.check == "profile" }).to be_empty
      end
    end

    it "flags excluded constructs such as [amend]" do
      body = <<~ADOC
        = Story With Amendment

        == Section

        [amend]
        Amended text.
      ADOC

      Dir.mktmpdir do |tmp|
        violations = runner.run(stage(tmp, prepared, body: body))
        profile_msgs = violations.select { |v| v.check == "profile" }.map(&:message)
        expect(profile_msgs.join("\n")).to include("AmendBlock")
      end
    end

    it "flags an empty section followed by another section or EOF" do
      body = <<~ADOC
        = Story With Empty Section

        == Empty Section

        == Next Section

        Actual content here.

        == Trailing Empty Section
      ADOC

      Dir.mktmpdir do |tmp|
        violations = runner.run(stage(tmp, prepared, body: body))
        profile_msgs = violations.select { |v| v.check == "profile" }.map(&:message)
        expect(profile_msgs.size).to eq(2)
        expect(profile_msgs.join("\n")).to include("Empty Section")
        expect(profile_msgs.join("\n")).to include("Trailing Empty Section")
      end
    end

    it "flags disallowed register attribute keys" do
      body = <<~ADOC
        = Story With Disallowed Register

        == Section

        [id="ok", role="highlight"]
        Some paragraph.
      ADOC

      Dir.mktmpdir do |tmp|
        violations = runner.run(stage(tmp, prepared, body: body))
        profile_msgs = violations.select { |v| v.check == "profile" }.map(&:message)
        expect(profile_msgs.join("\n")).to include("role")
      end
    end
  end

  describe "LifecycleCheck" do
    it "flags retracted items without supersedes" do
      item = prepared
      item.status = "retracted"
      item.version = 2
      item.timestamps.published = Time.parse("2026-09-01T09:00:00+08:00")
      Dir.mktmpdir do |tmp|
        messages = runner.run(stage(tmp, item)).map(&:message)
        expect(messages.join("\n")).to include("supersedes required for status retracted")
      end
    end

    it "flags version 1 items with supersedes set" do
      item = prepared
      item.status = "published"
      item.version = 1
      item.supersedes = "urn:ribose:news:2026-09-01:earlier"
      item.timestamps.published = Time.parse("2026-09-01T09:00:00+08:00")
      Dir.mktmpdir do |tmp|
        violations = runner.run(stage(tmp, item))
        lifecycle_msgs = violations.select { |v| v.check == "lifecycle" }.map(&:message)
        expect(lifecycle_msgs.join("\n")).to include("supersedes not allowed on version 1")
      end
    end
  end

  describe "VersionChainCheck" do
    it "accepts a valid v1 published and v2 corrected supersedes pair" do
      v1 = prepared
      v1.status = "published"
      v1.version = 1
      v1.timestamps.published = Time.parse("2026-09-01T09:00:00+08:00")

      v2 = prepared
      v2.status = "corrected"
      v2.version = 2
      v2.supersedes = v1.id
      v2.timestamps.published = Time.parse("2026-09-02T09:00:00+08:00")

      Dir.mktmpdir do |tmp|
        stage(tmp, v1, subdir: "2026/09/story-v1")
        records = stage(tmp, v2, subdir: "2026/09/story-v2")
        expect(runner.run(records)).to be_empty
      end
    end

    it "flags duplicate (id, version) pairs" do
      item1 = prepared
      item2 = prepared

      Dir.mktmpdir do |tmp|
        stage(tmp, item1, subdir: "2026/09/story-a")
        records = stage(tmp, item2, subdir: "2026/09/story-b")
        chain_msgs = runner.run(records).select { |v| v.check == "version_chain" }.map(&:message)
        expect(chain_msgs.join("\n")).to include("duplicate (id, version)")
      end
    end

    it "flags supersedes pointing to a non-existent item" do
      v2 = prepared
      v2.status = "corrected"
      v2.version = 2
      v2.supersedes = "urn:ribose:news:2026-09-01:missing"
      v2.timestamps.published = Time.parse("2026-09-02T09:00:00+08:00")

      Dir.mktmpdir do |tmp|
        records = stage(tmp, v2)
        chain_msgs = runner.run(records).select { |v| v.check == "version_chain" }.map(&:message)
        expect(chain_msgs.join("\n")).to include("has no earlier version")
      end
    end

    it "flags supersedes when no earlier version exists (only same or newer version)" do
      v2 = prepared
      v2.status = "corrected"
      v2.version = 2
      v2.supersedes = v2.id
      v2.timestamps.published = Time.parse("2026-09-02T09:00:00+08:00")

      Dir.mktmpdir do |tmp|
        records = stage(tmp, v2)
        chain_msgs = runner.run(records).select { |v| v.check == "version_chain" }.map(&:message)
        expect(chain_msgs.join("\n")).to include("has no earlier version")
      end
    end
  end

  it "handles items omitting optional collections without crashing" do
    item = prepared
    item.subjects = nil
    item.media = nil
    item.links = nil
    item.distribution = nil
    Dir.mktmpdir do |tmp|
      expect(runner.run(stage(tmp, item))).to be_empty
    end
  end

  it "does not false-positive on prose mentioning AmendBlock or [amend] inside a listing block" do
    body = <<~ADOC
      = Sample story

      == Notes

      This article discusses AmendBlock concepts without using them.

      [source,adoc]
      ----
      [amend]
      example inside listing
      ----
    ADOC
    Dir.mktmpdir do |tmp|
      records = stage(tmp, prepared, body: body)
      expect(runner.run(records)).to be_empty
    end
  end
end
