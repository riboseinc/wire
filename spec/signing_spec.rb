# frozen_string_literal: true

require "open3"
require "openssl"

RSpec.describe Wire::Signing do
  let(:sample_dir) { File.expand_path("../items/2026/09/ribose-wire-format", __dir__) }
  let(:keypair) { OpenSSL::PKey.generate_key("ED25519") }
  let(:other_keypair) { OpenSSL::PKey.generate_key("ED25519") }
  let(:signer_id) { "ribose-com" }
  let(:key_id) { "2026-01" }
  let(:signed_at) { Time.utc(2026, 12, 14, 0, 0, 0) }

  def stage_article(dir)
    FileUtils.mkdir_p(dir)
    FileUtils.cp(File.join(sample_dir, "item.yaml"), File.join(dir, "item.yaml"))
    FileUtils.cp(File.join(sample_dir, "body.adoc"), File.join(dir, "body.adoc"))
    FileUtils.cp_r(File.join(sample_dir, "media"), dir)
  end

  def build_registry(site: signer_id, id: key_id, pkey: keypair)
    registry = Wire::Signing::KeyRegistry.new
    registry.register(site: site, key_id: id, public_key: pkey.public_to_pem)
    registry
  end

  describe Wire::Signing::Verifier do
    it "verifies a valid signed fixture cleanly" do
      Dir.mktmpdir do |tmp|
        article_dir = File.join(tmp, "article")
        stage_article(article_dir)

        Wire::Signing::Signer.new(
          private_key: keypair,
          key_id: key_id,
          signer: signer_id,
          now: signed_at
        ).sign(article_dir)

        result = described_class.new(build_registry).verify(article_dir)
        expect(result.valid?).to be true
        expect(result.status).to eq(:verified)
        expect(result.signer).to eq(signer_id)
        expect(result.key_id).to eq(key_id)
        expect(result.reason).to be_nil
      end
    end

    it "fails on body bit-flip (single byte change in body.adoc)" do
      Dir.mktmpdir do |tmp|
        article_dir = File.join(tmp, "article")
        stage_article(article_dir)
        Wire::Signing::Signer.new(private_key: keypair, key_id: key_id, signer: signer_id, now: signed_at)
                             .sign(article_dir)

        body_path = File.join(article_dir, "body.adoc")
        bytes = File.binread(body_path)
        flipped = bytes.dup
        flipped.setbyte(0, bytes.getbyte(0) ^ 0x01)
        File.binwrite(body_path, flipped)

        result = described_class.new(build_registry).verify(article_dir)
        expect(result.valid?).to be false
        expect(result.status).to eq(:tampered)
        expect(result.reason).to include("body.adoc")
      end
    end

    it "fails on media swap, added media file, or deleted media file" do
      Dir.mktmpdir do |tmp|
        # 1. Modified media file
        dir_mod = File.join(tmp, "mod")
        stage_article(dir_mod)
        Wire::Signing::Signer.new(private_key: keypair, key_id: key_id, signer: signer_id, now: signed_at)
                             .sign(dir_mod)
        File.write(File.join(dir_mod, "media/hero.svg"), "<svg>swapped</svg>\n")

        res_mod = described_class.new(build_registry).verify(dir_mod)
        expect(res_mod.valid?).to be false
        expect(res_mod.status).to eq(:tampered)

        # 2. Extra media file added
        dir_add = File.join(tmp, "add")
        stage_article(dir_add)
        Wire::Signing::Signer.new(private_key: keypair, key_id: key_id, signer: signer_id, now: signed_at)
                             .sign(dir_add)
        File.write(File.join(dir_add, "media/extra.png"), "extra-bytes")

        res_add = described_class.new(build_registry).verify(dir_add)
        expect(res_add.valid?).to be false
        expect(res_add.status).to eq(:tampered)

        # 3. Media file deleted
        dir_del = File.join(tmp, "del")
        stage_article(dir_del)
        Wire::Signing::Signer.new(private_key: keypair, key_id: key_id, signer: signer_id, now: signed_at)
                             .sign(dir_del)
        File.delete(File.join(dir_del, "media/hero.svg"))

        res_del = described_class.new(build_registry).verify(dir_del)
        expect(res_del.valid?).to be false
        expect(res_del.status).to eq(:tampered)
      end
    end

    it "fails on item.yaml tamper" do
      Dir.mktmpdir do |tmp|
        article_dir = File.join(tmp, "article")
        stage_article(article_dir)
        Wire::Signing::Signer.new(private_key: keypair, key_id: key_id, signer: signer_id, now: signed_at)
                             .sign(article_dir)

        item_path = File.join(article_dir, "item.yaml")
        File.write(item_path, "#{File.read(item_path)}\n# tampered\n")

        result = described_class.new(build_registry).verify(article_dir)
        expect(result.valid?).to be false
        expect(result.status).to eq(:tampered)
        expect(result.reason).to include("item.yaml")
      end
    end

    it "fails on wrong key or unknown keyId" do
      Dir.mktmpdir do |tmp|
        article_dir = File.join(tmp, "article")
        stage_article(article_dir)
        Wire::Signing::Signer.new(private_key: other_keypair, key_id: key_id, signer: signer_id, now: signed_at)
                             .sign(article_dir)

        # Different Ed25519 key for registered (signer, keyId)
        wrong_key_res = described_class.new(build_registry).verify(article_dir)
        expect(wrong_key_res.valid?).to be false
        expect(wrong_key_res.status).to eq(:tampered)

        # Unknown keyId in registry
        unknown_key_res = described_class.new(build_registry(id: "other-key-id")).verify(article_dir)
        expect(unknown_key_res.valid?).to be false
        expect(unknown_key_res.status).to eq(:unverifiable)
      end
    end

    it "reports :unsigned when signature.json is absent" do
      Dir.mktmpdir do |tmp|
        article_dir = File.join(tmp, "article")
        stage_article(article_dir)

        result = described_class.new(build_registry).verify(article_dir)
        expect(result.valid?).to be false
        expect(result.status).to eq(:unsigned)
      end
    end
  end

  describe "Publisher and CLI signing integration" do
    it "publishes keys and signs articles via Publisher and verifies via CLI" do
      Dir.mktmpdir do |tmp|
        items_dir = File.join(tmp, "items/2026/09/story")
        stage_article(items_dir)

        keys_dir = File.join(tmp, "keys")
        FileUtils.mkdir_p(File.join(keys_dir, signer_id))
        pub_pem = keypair.public_to_pem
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

        out_dir = File.join(tmp, "publish")
        records = Wire::ItemLoader.new(root: File.join(tmp, "items")).records
        Wire::Publish::Publisher.new(
          items_root: File.join(tmp, "items"),
          output_dir: out_dir,
          base_url: "https://news.example",
          now: signed_at,
          keys_dir: keys_dir,
          signing_key: keypair.private_to_pem,
          key_id: key_id
        ).call(records)

        article_dir = File.join(out_dir, "articles/2026-09-02-ribose-wire-format/1")
        expect(File).to exist(File.join(out_dir, "keys/index.json"))
        expect(File).to exist(File.join(out_dir, "keys/#{signer_id}/#{key_id}.pub"))
        expect(File).to exist(File.join(article_dir, "signature.json"))

        exe = File.expand_path("../exe/wire", __dir__)
        stdout, _stderr, status = Open3.capture3(
          "bundle", "exec", exe, "verify",
          "--article", article_dir,
          "--keys", File.join(out_dir, "keys")
        )
        expect(status.exitstatus).to eq(0)
        expect(stdout).to include("OK: verified")
      end
    end
  end
end
