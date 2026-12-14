# frozen_string_literal: true

require "open3"

RSpec.describe Wire::Immutability::Checker do
  let(:sample_dir) { File.expand_path("../items/2026/09/ribose-wire-format", __dir__) }

  def git!(repo, *args)
    stdout, stderr, status = Open3.capture3("git", *args, chdir: repo)
    raise "git #{args.join(' ')} failed: #{stderr}" unless status.success?

    stdout
  end

  def init_repo(repo)
    git!(repo, "init", "-b", "main")
    git!(repo, "config", "user.name", "Test User")
    git!(repo, "config", "user.email", "test@example.com")
  end

  def write_item(repo, rel_dir, status:, version: 1, supersedes: nil, embargo: nil)
    dir = File.join(repo, rel_dir)
    FileUtils.mkdir_p(dir)
    item = Wire::Models::NewsItem.from_yaml(File.read(File.join(sample_dir, "item.yaml")))
    item.status = status
    item.version = version
    item.supersedes = supersedes
    item.embargo = embargo
    File.write(File.join(dir, "item.yaml"), item.to_yaml)
    FileUtils.cp(File.join(sample_dir, "body.adoc"), dir)
    FileUtils.cp_r(File.join(sample_dir, "media"), dir)
    item
  end

  def commit_all(repo, message)
    git!(repo, "add", "-A")
    git!(repo, "commit", "-m", message)
  end

  it "passes when adding a new version (v2) alongside an untouched published v1" do
    Dir.mktmpdir do |repo|
      init_repo(repo)
      write_item(repo, "items/2026/09/story-v1", status: "published", version: 1)
      commit_all(repo, "publish v1")
      base_sha = git!(repo, "rev-parse", "HEAD").strip

      write_item(
        repo,
        "items/2026/09/story-v2",
        status: "corrected",
        version: 2,
        supersedes: "urn:ribose:news:2026-09-02:ribose-wire-format"
      )
      commit_all(repo, "publish v2 correction")

      violations = described_class.new(repo_root: repo, base_ref: base_sha).call
      expect(violations).to be_empty
    end
  end

  it "passes when modifying a draft or scheduled item in place" do
    Dir.mktmpdir do |repo|
      init_repo(repo)
      write_item(repo, "items/2026/09/draft-story", status: "draft", version: 1)
      write_item(repo, "items/2026/09/scheduled-story", status: "scheduled", version: 1)
      commit_all(repo, "add draft and scheduled items")
      base_sha = git!(repo, "rev-parse", "HEAD").strip

      File.write(File.join(repo, "items/2026/09/draft-story/body.adoc"), "Updated draft body\n")
      File.write(File.join(repo, "items/2026/09/scheduled-story/body.adoc"), "Updated scheduled body\n")
      commit_all(repo, "edit draft and scheduled items")

      violations = described_class.new(repo_root: repo, base_ref: base_sha).call
      expect(violations).to be_empty
    end
  end

  it "detects committed tampering with a published item's body.adoc, item.yaml, media, or deleted files" do
    Dir.mktmpdir do |repo|
      init_repo(repo)
      write_item(repo, "items/2026/09/story-v1", status: "published", version: 1)
      commit_all(repo, "publish v1")
      base_sha = git!(repo, "rev-parse", "HEAD").strip

      # Tamper with body.adoc
      File.write(File.join(repo, "items/2026/09/story-v1/body.adoc"), "Silently edited body\n")
      # Tamper with item.yaml
      item_yaml_path = File.join(repo, "items/2026/09/story-v1/item.yaml")
      File.write(item_yaml_path, "#{File.read(item_yaml_path)}\n# tampered\n")
      # Delete media file
      File.delete(File.join(repo, "items/2026/09/story-v1/media/hero.svg"))
      commit_all(repo, "silent tamper")

      violations = described_class.new(repo_root: repo, base_ref: base_sha).call

      expect(violations.map(&:path)).to contain_exactly(
        "items/2026/09/story-v1/body.adoc",
        "items/2026/09/story-v1/item.yaml",
        "items/2026/09/story-v1/media/hero.svg"
      )
      expect(violations.map(&:status)).to contain_exactly("modified", "modified", "deleted")
      expect(violations).to all(have_attributes(
        item_id: "urn:ribose:news:2026-09-02:ribose-wire-format",
        version: 1
      ))
      expect(violations.first.message).to include("immutable")
    end
  end

  it "detects working-tree tampering including media edits and untracked files" do
    Dir.mktmpdir do |repo|
      init_repo(repo)
      write_item(repo, "items/2026/09/story-v1", status: "published", version: 1)
      commit_all(repo, "publish v1")

      # Uncommitted edit to media
      File.write(File.join(repo, "items/2026/09/story-v1/media/hero.svg"), "<svg>tampered</svg>\n")
      # Untracked file added inside published directory
      File.write(File.join(repo, "items/2026/09/story-v1/extra.txt"), "sneaky\n")

      violations = described_class.new(repo_root: repo, base_ref: "HEAD").call

      expect(violations.map(&:path)).to contain_exactly(
        "items/2026/09/story-v1/media/hero.svg",
        "items/2026/09/story-v1/extra.txt"
      )
      expect(violations.map(&:status)).to contain_exactly("modified", "added")
    end
  end

  it "treats corrected and retracted items as immutable" do
    Dir.mktmpdir do |repo|
      init_repo(repo)
      write_item(repo, "items/2026/09/story-corrected", status: "corrected", version: 2,
                 supersedes: "urn:ribose:news:2026-09-02:ribose-wire-format")
      write_item(repo, "items/2026/09/story-retracted", status: "retracted", version: 3,
                 supersedes: "urn:ribose:news:2026-09-02:ribose-wire-format")
      commit_all(repo, "publish corrected and retracted")

      File.write(File.join(repo, "items/2026/09/story-corrected/body.adoc"), "tampered\n")
      File.delete(File.join(repo, "items/2026/09/story-retracted/body.adoc"))

      violations = described_class.new(repo_root: repo, base_ref: "HEAD").call
      expect(violations.map(&:path)).to contain_exactly(
        "items/2026/09/story-corrected/body.adoc",
        "items/2026/09/story-retracted/body.adoc"
      )
    end
  end

  it "integrates with the CLI verify-immutability subcommand" do
    Dir.mktmpdir do |repo|
      init_repo(repo)
      write_item(repo, "items/2026/09/story-v1", status: "published", version: 1)
      commit_all(repo, "publish v1")

      exe = File.expand_path("../exe/wire", __dir__)
      stdout, _stderr, status = Open3.capture3(
        "bundle", "exec", exe, "verify-immutability",
        "--base", "HEAD", "--items", "items", "--repo", repo
      )
      expect(status.exitstatus).to eq(0)
      expect(stdout).to include("OK: no published versions modified since HEAD")

      File.write(File.join(repo, "items/2026/09/story-v1/body.adoc"), "tampered\n")
      stdout, _stderr, status = Open3.capture3(
        "bundle", "exec", exe, "verify-immutability",
        "--base", "HEAD", "--items", "items", "--repo", repo
      )
      expect(status.exitstatus).to eq(1)
      expect(stdout).to include("items/2026/09/story-v1/body.adoc")

      _stdout, stderr, status = Open3.capture3(
        "bundle", "exec", exe, "verify-immutability",
        "--base", "refs/heads/does-not-exist", "--items", "items", "--repo", repo
      )
      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("immutability check error:")
    end
  end

  it "treats a scheduled item whose embargo has passed as immutable" do
    Dir.mktmpdir do |repo|
      init_repo(repo)
      write_item(repo, "items/2026/09/story-scheduled", status: "scheduled", version: 1,
                 embargo: Time.parse("2026-09-01T09:00:00+08:00"))
      commit_all(repo, "schedule item")

      File.write(File.join(repo, "items/2026/09/story-scheduled/body.adoc"), "tampered after embargo\n")

      before_embargo = described_class.new(
        repo_root: repo, base_ref: "HEAD", now: Time.parse("2026-09-01T08:00:00+08:00")
      ).call
      expect(before_embargo).to be_empty

      after_embargo = described_class.new(
        repo_root: repo, base_ref: "HEAD", now: Time.parse("2026-09-01T10:00:00+08:00")
      ).call
      expect(after_embargo.map(&:path)).to eq(["items/2026/09/story-scheduled/body.adoc"])
    end
  end
end
