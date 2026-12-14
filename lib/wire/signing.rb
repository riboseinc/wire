# frozen_string_literal: true

require "base64"
require "date"
require "digest"
require "json"
require "openssl"
require "pathname"
require "time"

module Wire
  module Signing
    class Error < StandardError; end

    # Computes canonical digests and signed payload bytes for wire-sig/1.0.
    module Canonical
      FORMAT = "wire-sig/1.0"
      ALGORITHM = "ed25519"

      module_function

      def sha256_file(path)
        Digest::SHA256.hexdigest(File.binread(path))
      end

      def sha256_string(str)
        Digest::SHA256.hexdigest(str.b)
      end

      def media_digests(article_dir)
        media_root = File.join(article_dir, "media")
        return {} unless Dir.exist?(media_root)

        base = Pathname.new(article_dir)
        files = Dir.glob(File.join(media_root, "**", "*")).select { |p| File.file?(p) }
        entries = files.map do |file_path|
          rel_path = Pathname.new(file_path).relative_path_from(base).to_s.tr("\\", "/")
          [rel_path, sha256_file(file_path)]
        end
        entries.sort_by { |rel_path, _| rel_path.encode("UTF-8").codepoints }.to_h
      end

      def media_manifest_string(media_hash)
        return "".encode("UTF-8") if media_hash.nil? || media_hash.empty?

        media_hash.keys
                  .sort_by { |k| k.encode("UTF-8").codepoints }
                  .map { |k| "#{k}\t#{media_hash[k]}\n" }
                  .join
                  .encode("UTF-8")
      end

      def compute_digests(article_dir)
        item_path = File.join(article_dir, "item.yaml")
        body_path = File.join(article_dir, "body.adoc")
        raise Error, "missing item.yaml in #{article_dir}" unless File.file?(item_path)
        raise Error, "missing body.adoc in #{article_dir}" unless File.file?(body_path)

        m_digests = media_digests(article_dir)
        m_manifest = sha256_string(media_manifest_string(m_digests))

        {
          "item.yaml" => sha256_file(item_path),
          "body.adoc" => sha256_file(body_path),
          "media" => m_digests,
          "mediaManifest" => m_manifest
        }
      end

      def payload(signer:, key_id:, digests:)
        [
          FORMAT,
          "signer:#{signer}",
          "keyId:#{key_id}",
          "item.yaml:#{digests.fetch('item.yaml')}",
          "body.adoc:#{digests.fetch('body.adoc')}",
          "mediaManifest:#{digests.fetch('mediaManifest')}",
          ""
        ].join("\n").encode("UTF-8")
      end
    end

    # Loads Ed25519 public keys from keys/index.json or {site}/{key_id}.pub files.
    class KeyRegistry
      def self.from_dir(dir)
        new(dir)
      end

      def initialize(keys_dir = nil)
        @keys = {}
        load_dir(keys_dir) if keys_dir && Dir.exist?(keys_dir)
      end

      def register(site:, key_id:, public_key:)
        pkey = public_key.is_a?(OpenSSL::PKey::PKey) ? public_key : OpenSSL::PKey.read(public_key)
        @keys[[site.to_s, key_id.to_s]] = pkey
      end

      def resolve(site, key_id)
        @keys[[site.to_s, key_id.to_s]]
      end

      def empty?
        @keys.empty?
      end

      private

      def load_dir(keys_dir)
        index_path = File.join(keys_dir, "index.json")
        if File.file?(index_path)
          load_index(keys_dir, index_path)
        else
          load_pub_files(keys_dir)
        end
      end

      def load_index(keys_dir, index_path)
        data = JSON.parse(File.read(index_path))
        Array(data["keys"]).each do |entry|
          next unless entry["algorithm"] == Canonical::ALGORITHM

          site = entry["site"]
          key_id = entry["keyId"]
          next if site.nil? || key_id.nil?

          pem = entry["publicKeyPem"]
          if pem.nil? || pem.empty?
            pub_path = File.join(keys_dir, site, "#{key_id}.pub")
            pem = File.read(pub_path) if File.file?(pub_path)
          end
          next if pem.nil? || pem.empty?

          register(site: site, key_id: key_id, public_key: pem)
        end
      end

      def load_pub_files(keys_dir)
        Dir.glob(File.join(keys_dir, "*", "*.pub")).sort.each do |pub_path|
          site = File.basename(File.dirname(pub_path))
          key_id = File.basename(pub_path, ".pub")
          register(site: site, key_id: key_id, public_key: File.read(pub_path))
        end
      end
    end

    # Signs a published article version directory and writes signature.json.
    class Signer
      def initialize(private_key:, key_id:, signer: nil, now: Time.now)
        @private_key = parse_private_key(private_key)
        @key_id = key_id.to_s
        @signer = signer&.to_s
        @now = now
      end

      def sign(article_dir, signer: @signer, signed_at: @now)
        effective_signer = signer || extract_signer(article_dir)
        raise Error, "signer is required" if effective_signer.nil? || effective_signer.empty?

        digests = Canonical.compute_digests(article_dir)
        payload = Canonical.payload(signer: effective_signer, key_id: @key_id, digests: digests)
        raw_sig = @private_key.sign(nil, payload)
        timestamp = signed_at.respond_to?(:call) ? signed_at.call : signed_at

        document = {
          "format" => Canonical::FORMAT,
          "algorithm" => Canonical::ALGORITHM,
          "signer" => effective_signer,
          "keyId" => @key_id,
          "signedAt" => timestamp.utc.iso8601,
          "digests" => digests,
          "signature" => Base64.strict_encode64(raw_sig)
        }

        File.write(File.join(article_dir, "signature.json"), "#{JSON.pretty_generate(document)}\n")
        document
      end

      private

      def parse_private_key(key)
        return key if key.is_a?(OpenSSL::PKey::PKey)

        OpenSSL::PKey.read(key.to_s)
      rescue OpenSSL::PKey::PKeyError => e
        raise Error, "invalid private key: #{e.message}"
      end

      def extract_signer(article_dir)
        item_path = File.join(article_dir, "item.yaml")
        raise Error, "missing item.yaml in #{article_dir}" unless File.file?(item_path)

        item = Models::NewsItem.from_yaml(File.read(item_path))
        item.origin&.site
      end
    end

    # Verifies a published article version directory against a KeyRegistry.
    class Verifier
      Result = Struct.new(:valid, :status, :signer, :key_id, :reason, keyword_init: true) do
        def valid?
          !!valid
        end
      end

      def initialize(key_registry)
        @key_registry = key_registry
      end

      def verify(article_dir)
        sig_path = File.join(article_dir, "signature.json")
        unless File.file?(sig_path)
          return Result.new(valid: false, status: :unsigned, reason: "signature.json not found")
        end

        doc = parse_signature_json(sig_path)
        return doc if doc.is_a?(Result)

        signer = doc["signer"]
        key_id = doc["keyId"]

        unless valid_envelope?(doc)
          return Result.new(valid: false, status: :tampered, signer: signer, key_id: key_id,
                            reason: "invalid signature.json envelope")
        end

        actual_digests = compute_actual_digests(article_dir, signer, key_id)
        return actual_digests if actual_digests.is_a?(Result)

        mismatch = digest_mismatch_reason(doc["digests"], actual_digests)
        if mismatch
          return Result.new(valid: false, status: :tampered, signer: signer, key_id: key_id,
                            reason: mismatch)
        end

        public_key = @key_registry&.resolve(signer, key_id)
        unless public_key
          return Result.new(valid: false, status: :unverifiable, signer: signer, key_id: key_id,
                            reason: "unknown signing key #{signer}/#{key_id}")
        end

        verify_cryptographic_signature(public_key, doc["signature"], actual_digests, signer, key_id)
      end

      private

      def parse_signature_json(sig_path)
        JSON.parse(File.read(sig_path))
      rescue JSON::ParserError => e
        Result.new(valid: false, status: :tampered, reason: "malformed signature.json: #{e.message}")
      end

      def valid_envelope?(doc)
        doc.is_a?(Hash) &&
          doc["format"] == Canonical::FORMAT &&
          doc["algorithm"] == Canonical::ALGORITHM &&
          doc["signer"].is_a?(String) && !doc["signer"].empty? &&
          doc["keyId"].is_a?(String) && !doc["keyId"].empty? &&
          doc["digests"].is_a?(Hash) &&
          doc["signature"].is_a?(String) && !doc["signature"].empty?
      end

      def compute_actual_digests(article_dir, signer, key_id)
        Canonical.compute_digests(article_dir)
      rescue Error => e
        Result.new(valid: false, status: :tampered, signer: signer, key_id: key_id, reason: e.message)
      end

      def digest_mismatch_reason(expected, actual)
        return "digest mismatch for item.yaml" unless expected["item.yaml"] == actual["item.yaml"]
        return "digest mismatch for body.adoc" unless expected["body.adoc"] == actual["body.adoc"]
        return "digest mismatch for media" unless expected["media"] == actual["media"]
        return "digest mismatch for mediaManifest" unless expected["mediaManifest"] == actual["mediaManifest"]

        nil
      end

      def verify_cryptographic_signature(public_key, sig_b64, actual_digests, signer, key_id)
        sig_bytes = Base64.strict_decode64(sig_b64)
        payload = Canonical.payload(signer: signer, key_id: key_id, digests: actual_digests)
        if public_key.verify(nil, sig_bytes, payload)
          Result.new(valid: true, status: :verified, signer: signer, key_id: key_id)
        else
          Result.new(valid: false, status: :tampered, signer: signer, key_id: key_id,
                     reason: "signature verification failed")
        end
      rescue ArgumentError, OpenSSL::PKey::PKeyError => e
        Result.new(valid: false, status: :tampered, signer: signer, key_id: key_id,
                   reason: "signature verification error: #{e.message}")
      end
    end

    # Verifies signature coverage across all published articles in a publish directory.
    class Coverage
      Failure = Struct.new(:id, :version, :path, :status, :reason, keyword_init: true)
      Result = Struct.new(:total, :verified, :failed, :failures, keyword_init: true) do
        def ok?
          failed.zero?
        end
      end

      def initialize(publish_dir:, keys_dir: nil, since: nil)
        @publish_dir = File.expand_path(publish_dir)
        @keys_dir = keys_dir ? File.expand_path(keys_dir) : File.join(@publish_dir, "keys")
        @since = parse_since(since)
      end

      def call
        news_path = File.join(@publish_dir, "news.json")
        raise Error, "missing news.json in #{@publish_dir}" unless File.file?(news_path)

        articles = JSON.parse(File.read(news_path))["articles"] || []
        selected = @since ? articles.select { |a| on_or_after_since?(a) } : articles

        registry = KeyRegistry.new(@keys_dir)
        verifier = Verifier.new(registry)

        verified_count = 0
        failures = []

        selected.each do |article|
          article_dir = File.join(@publish_dir, article["path"].to_s)
          res = verifier.verify(article_dir)
          if res.valid?
            verified_count += 1
          else
            failures << Failure.new(
              id: article["id"],
              version: article["version"],
              path: article["path"],
              status: res.status,
              reason: res.reason
            )
          end
        end

        Result.new(
          total: selected.size,
          verified: verified_count,
          failed: failures.size,
          failures: failures
        )
      end

      private

      def parse_since(since)
        return nil if since.nil?
        return since.to_time.utc if since.is_a?(Date) && !since.is_a?(DateTime)
        return since.utc if since.is_a?(Time)

        str = since.to_s.strip
        return nil if str.empty?

        if /\A\d{4}-\d{2}-\d{2}\z/.match?(str)
          d = Date.iso8601(str)
          Time.utc(d.year, d.month, d.day)
        else
          Time.parse(str).utc
        end
      end

      def on_or_after_since?(article)
        published = article["published"]
        return true if published.nil? || published.to_s.empty?

        Time.parse(published.to_s).utc >= @since
      end
    end
  end
end
