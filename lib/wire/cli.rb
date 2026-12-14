# frozen_string_literal: true

require "optparse"

module Wire
  # Command-line interface. Commands are registered in COMMANDS; adding
  # one is a new key, not a modified dispatch (OCP).
  class CLI
    COMMANDS = {}

    def self.register(name, &handler)
      COMMANDS[name.to_s] = handler
    end

    register("validate") do |argv|
      options = { items: "items" }
      OptionParser.new { |o| o.on("--items DIR") { |d| options[:items] = d } }.parse(argv)
      loader = ItemLoader.new(root: File.expand_path(options[:items]))
      runner = Validation::Runner.build
      violations = runner.run(loader.records)
      if violations.empty?
        puts "OK: #{loader.records.size} item(s) valid"
      else
        violations.each { |v| puts "#{v.check}: #{v.item_id}: #{v.message}" }
        exit 1
      end
    end

    register("publish") do |argv|
      options = { items: "items", out: "publish", now: Time.now, key: ENV["WIRE_SIGNING_KEY"] }
      OptionParser.new do |o|
        o.on("--items DIR") { |d| options[:items] = d }
        o.on("--out DIR") { |d| options[:out] = d }
        o.on("--now TIME") { |t| options[:now] = Time.parse(t) }
        o.on("--key FILE") { |k| options[:key] = k }
        o.on("--key-id ID") { |id| options[:key_id] = id }
        o.on("--keys-dir DIR") { |d| options[:keys_dir] = d }
      end.parse(argv)
      loader = ItemLoader.new(root: File.expand_path(options[:items]))
      runner = Validation::Runner.build
      violations = runner.run(loader.records)
      unless violations.empty?
        violations.each { |v| puts "#{v.check}: #{v.item_id}: #{v.message}" }
        abort "validation failed; nothing published"
      end
      signing_key = load_signing_key(options[:key]) if options[:key] && !options[:key].empty?
      result = Publish::Publisher.new(
        items_root: loader.root,
        output_dir: File.expand_path(options[:out]),
        base_url: "https://news.ribose.com",
        now: options[:now],
        keys_dir: options[:keys_dir] ? File.expand_path(options[:keys_dir]) : nil,
        signing_key: signing_key,
        key_id: options[:key_id]
      ).call(loader.records)
      puts "published #{result.published_ids.size} item(s) to #{result.output_dir}"
      result.skipped.each { |id, status| puts "skipped #{id} (#{status})" }
    end

    register("verify-immutability") do |argv|
      options = { base: "origin/main", items: "items", repo: Dir.pwd }
      OptionParser.new do |o|
        o.on("--base REF") { |r| options[:base] = r }
        o.on("--items DIR") { |d| options[:items] = d }
        o.on("--repo DIR") { |d| options[:repo] = d }
      end.parse(argv)
      begin
        violations = Immutability::Checker.new(
          repo_root: File.expand_path(options[:repo]),
          items_dir: options[:items],
          base_ref: options[:base]
        ).call
      rescue Immutability::Error => e
        warn "immutability check error: #{e.message}"
        exit 1
      end
      if violations.empty?
        puts "OK: no published versions modified since #{options[:base]}"
      else
        violations.each { |v| puts "#{v.item_id} (v#{v.version}): #{v.message}" }
        exit 1
      end
    end

    register("sign") do |argv|
      options = { dir: "publish", key: ENV["WIRE_SIGNING_KEY"] }
      OptionParser.new do |o|
        o.on("--dir DIR") { |d| options[:dir] = d }
        o.on("--key FILE") { |k| options[:key] = k }
        o.on("--key-id ID") { |id| options[:key_id] = id }
      end.parse(argv)

      abort "error: --key (or WIRE_SIGNING_KEY) is required" if options[:key].nil? || options[:key].empty?
      abort "error: --key-id is required" if options[:key_id].nil? || options[:key_id].empty?

      publish_dir = File.expand_path(options[:dir])
      signing_key = load_signing_key(options[:key])
      signer = Signing::Signer.new(private_key: signing_key, key_id: options[:key_id])

      article_dirs = Dir.glob(File.join(publish_dir, "articles", "*", "*", "item.yaml"))
                        .sort
                        .map { |p| File.dirname(p) }
      abort "error: no articles found in #{publish_dir}" if article_dirs.empty?

      article_dirs.each do |article_dir|
        doc = signer.sign(article_dir)
        puts "signed #{article_dir} (#{doc['signer']}/#{doc['keyId']})"
      end
    end

    register("verify") do |argv|
      options = { keys: "publish/keys" }
      OptionParser.new do |o|
        o.on("--article DIR") { |d| options[:article] = d }
        o.on("--keys DIR") { |d| options[:keys] = d }
      end.parse(argv)

      abort "error: --article DIR is required" if options[:article].nil? || options[:article].empty?

      registry = Signing::KeyRegistry.new(File.expand_path(options[:keys]))
      result = Signing::Verifier.new(registry).verify(File.expand_path(options[:article]))

      if result.valid?
        puts "OK: #{result.status} (#{result.signer}/#{result.key_id})"
      else
        puts "FAILED: #{result.status} (#{result.reason})"
        exit 1
      end
    end

    register("verify-all") do |argv|
      options = { dir: "publish" }
      OptionParser.new do |o|
        o.on("--dir DIR") { |d| options[:dir] = d }
        o.on("--keys DIR") { |d| options[:keys] = d }
        o.on("--since DATE") { |s| options[:since] = s }
      end.parse(argv)

      result = Signing::Coverage.new(
        publish_dir: options[:dir],
        keys_dir: options[:keys],
        since: options[:since]
      ).call

      result.failures.each do |f|
        puts "FAILED: #{f.path} (#{f.id} v#{f.version}) [#{f.status}] #{f.reason}"
      end
      puts "verified: #{result.verified}, failed: #{result.failed} (total: #{result.total})"
      exit 1 unless result.ok?
    end

    def self.load_signing_key(key_or_path)
      if key_or_path.lstrip.start_with?("-----BEGIN")
        key_or_path
      elsif File.file?(key_or_path)
        File.read(key_or_path)
      else
        abort "error: signing key file not found: #{key_or_path}"
      end
    end

    def self.run(argv)
      command = argv.shift
      handler = COMMANDS[command]
      usage = "usage: wire {validate|publish|verify-immutability|sign|verify|verify-all} [options]"
      abort usage unless handler

      handler.call(argv)
    end
  end
end
