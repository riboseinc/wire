# frozen_string_literal: true

require "open3"
require "openssl"

RSpec.describe Wire::Signing::Coverage do
  let(:sample_dir) { File.expand_path("../items/2026/09/ribose-wire-format", __dir__) }
  let(:keypair) { OpenSSL::PKey.generate_key("ED25519") }
  let(:signer_id) { "ribose-com" }
  let(:key_id) { "2026-01" }

  def write_keys(keys_dir, pkey)
    FileUtils.mkdir_p(File.join(keys_dir, signer_id))
    pub_pem = pkey.public_to_pem
    File.write(File.join(keys_dir, signer_id, "#{key_id}.pub"), pub_pem)
    File.write(File.join(keys_dir, "index.json"), JSON.pretty_generate(
      "keys" => [{
        "site" => signer_id,
        "keyId" => key_id,
        "algorithm" => "ed25519",
        "path" => "keys/#{signer_id}/#{key_id}.pub",
        "publicKeyPem" => pub_pem
      }]
    ))
  end

  def stage_published(items_root, subdir:, version:, published_at:, supersedes: nil, status: "published")
    dir = File.join(items_root, subdir)
    FileUtils.mkdir_p(dir)
    item = Wire::Models::NewsItem.from_yaml(File.read(File.join(sample_dir, "item.yaml")))
    item.status = status
    item.version = version
    item.supersedes = supersedes
    item.embargo = nil
    item.timestamps.published = Time.parse(published_at)
    File.write(File.join(dir, "item.yaml"), item.to_yaml)
    FileUtils.cp(File.join(sample_dir, "body.adoc"), dir)
    FileUtils.cp_r(File.join(sample_dir, "media"), dir)
  end

  it "passes when 100% of items published after gate date are validly signed" do
    Dir.mktmpdir do |tmp|
      items_root = File.join(tmp, "items")
      keys_dir = File.join(tmp, "keys")
      out_dir = File.join(tmp, "publish")
      write_keys(keys_dir, keypair)

      stage_published(items_root, subdir: "v1", version: 1, published_at: "2026-08-30T10:00:00Z")
      stage_published(items_root, subdir: "v2", version: 2, published_at: "2026-09-02T10:00:00Z",
                                  supersedes: "urn:ribose:news:2026-09-02:ribose-wire-format", status: "corrected")

      records = Wire::ItemLoader.new(root: items_root).records
      Wire::Publish::Publisher.new(
        items_root: items_root,
        output_dir: out_dir,
        base_url: "https://news.example",
        now: Time.utc(2026, 9, 3),
        keys_dir: keys_dir,
        signing_key: keypair,
        key_id: key_id
      ).call(records)

      result = described_class.new(publish_dir: out_dir, since: "2026-09-01").call
      expect(result.ok?).to be true
      expect(result.total).to eq(1)
      expect(result.verified).to eq(1)
      expect(result.failed).to eq(0)
      expect(result.failures).to be_empty
    end
  end

  it "fails when any item after gate date is unsigned or tampered and ignores items before --since" do
    Dir.mktmpdir do |tmp|
      items_root = File.join(tmp, "items")
      keys_dir = File.join(tmp, "keys")
      out_dir = File.join(tmp, "publish")
      write_keys(keys_dir, keypair)

      stage_published(items_root, subdir: "v1", version: 1, published_at: "2026-08-15T10:00:00Z")
      stage_published(items_root, subdir: "v2", version: 2, published_at: "2026-09-02T10:00:00Z",
                                  supersedes: "urn:ribose:news:2026-09-02:ribose-wire-format", status: "corrected")

      records = Wire::ItemLoader.new(root: items_root).records
      # Publish without signing first
      Wire::Publish::Publisher.new(
        items_root: items_root,
        output_dir: out_dir,
        base_url: "https://news.example",
        now: Time.utc(2026, 9, 3),
        keys_dir: keys_dir
      ).call(records)

      # v1 (before 2026-09-01) is unsigned, v2 (after 2026-09-01) is unsigned -> fails
      unsigned_res = described_class.new(publish_dir: out_dir, since: "2026-09-01").call
      expect(unsigned_res.ok?).to be false
      expect(unsigned_res.total).to eq(1)
      expect(unsigned_res.verified).to eq(0)
      expect(unsigned_res.failed).to eq(1)
      expect(unsigned_res.failures.first.status).to eq(:unsigned)

      # Now sign ONLY v2 (leave v1 unsigned before gate date) -> passes with since: 2026-09-01
      v2_dir = File.join(out_dir, "articles/2026-09-02-ribose-wire-format/2")
      Wire::Signing::Signer.new(private_key: keypair, key_id: key_id, signer: signer_id).sign(v2_dir)

      gated_res = described_class.new(publish_dir: out_dir, since: "2026-09-01").call
      expect(gated_res.ok?).to be true
      expect(gated_res.total).to eq(1)
      expect(gated_res.verified).to eq(1)

      # Tamper v2 body -> fails
      File.write(File.join(v2_dir, "body.adoc"), "tampered\n")
      tampered_res = described_class.new(publish_dir: out_dir, since: "2026-09-01").call
      expect(tampered_res.ok?).to be false
      expect(tampered_res.failed).to eq(1)
      expect(tampered_res.failures.first.status).to eq(:tampered)
    end
  end

  it "passes on the repository's committed publish/ directory" do
    repo_publish = File.expand_path("../publish", __dir__)
    result = described_class.new(publish_dir: repo_publish).call
    expect(result.ok?).to be true
    expect(result.total).to be >= 2
    expect(result.verified).to eq(result.total)
    expect(result.failed).to eq(0)

    script = File.expand_path("../scripts/verify-all-signatures.rb", __dir__)
    stdout, _stderr, status = Open3.capture3("bundle", "exec", "ruby", script, "--dir", repo_publish)
    expect(status.exitstatus).to eq(0)
    expect(stdout).to include("verified: #{result.total}, failed: 0 (total: #{result.total})")
  end
end
