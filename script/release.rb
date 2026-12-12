# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "open3"
require_relative "verify_package"

# 发布只接受当前提交对应的 CI 构件；上传结果不明时只重试读取。
class Release
  HOST = "https://rubygems.org"
  class Error < StandardError; end

  def initialize(artifact, uploader: Kernel.method(:system))
    @artifact = File.expand_path(artifact)
    @uploader = uploader
    @spec = Gem::Specification.load(File.join(PackageVerification::ROOT, "inet.gemspec"))
    @checksum = Digest::SHA256.file(@artifact).hexdigest
  end

  def run(command, prepared: nil)
    raise Error, "Expected prepare or publish" unless %w[prepare publish].include?(command)
    if command == "publish" && !%w[push published].include?(prepared)
      raise Error, "Missing or invalid preparation decision"
    end

    PackageVerification.verify(@artifact)
    validate_context!
    notes = self.class.release_notes(File.read("CHANGELOG.md"), version: @spec.version.to_s)
    decision = self.class.decision(metadata, tag_commit: tag_commit, head: ENV.fetch("GITHUB_SHA"),
                                             ref_type: ENV.fetch("GITHUB_REF_TYPE"), version: @spec.version.to_s,
                                             checksum: @checksum)
    return prepare(decision, notes) if command == "prepare"

    # 准备阶段已经确认上传时，后续的 404 不能重新授权上传。
    if decision == :skip || (prepared == "published" && decision != :published)
      raise Error, "Release state is unconfirmed after preparation. Check RubyGems SHA256 #{@checksum}."
    end

    publish(decision)
  end

  def self.decision(metadata, tag_commit:, head:, ref_type:, version:, checksum:)
    if metadata.nil?
      raise Error, "Release tag exists but RubyGems version is unconfirmed" if tag_commit

      return :push
    end

    unless metadata.values_at("name", "version", "platform", "yanked") == ["inet", version, "ruby", false]
      raise Error, "RubyGems returned a different or yanked version"
    end

    if tag_commit && tag_commit != head
      return :skip if ref_type == "branch"

      raise Error, "Release tag points to another commit"
    end

    digest = metadata.fetch("sha") { raise Error, "RubyGems metadata is missing SHA256" }
    raise Error, "Published version has different bytes; bump Inet::VERSION" unless digest == checksum

    :published
  end

  def self.latest?(tags, version)
    candidate = Gem::Version.new(version)
    tags.grep(/\Av\d+\.\d+\.\d+\z/).all? { |tag| candidate >= Gem::Version.new(tag.delete_prefix("v")) }
  end

  def self.release_notes(changelog, version:)
    heading = /^## #{Regexp.escape(version)}(?:[ \t][^\n]*)?$/
    _, title, rest = changelog.partition(heading)
    raise Error, "CHANGELOG.md needs a section for #{version}" if title.empty?

    notes = rest.partition(/^## /).first.strip
    raise Error, "Release notes are empty" if notes.empty?

    notes
  end

  private

  def prepare(decision, notes)
    File.write("pkg/release-notes.md", notes)
    File.open(ENV.fetch("GITHUB_OUTPUT"), "a") do |file|
      file.puts "decision=#{decision}"
      file.puts "tag=v#{@spec.version}"
      file.puts "artifact=#{@spec.file_name}"
    end
    puts "Release decision: #{decision} (#{@spec.full_name}, SHA256 #{@checksum})"
  end

  def validate_context!
    raise Error, "Release must run in gatework/inet Actions" unless ENV["GITHUB_ACTIONS"] == "true" &&
                                                                    ENV["GITHUB_REPOSITORY"] == "gatework/inet"
    raise Error, "Release version must be X.Y.Z" unless @spec.version.to_s.match?(/\A\d+\.\d+\.\d+\z/)
    unless git("rev-parse", "HEAD").strip == ENV["GITHUB_SHA"]
      raise Error, "Checkout differs from the triggering commit"
    end

    raise Error, "Checkout has uncommitted files" unless git("status", "--porcelain", "-uall").empty?
    raise Error, "Release requires main" unless ENV.values_at("GITHUB_REF_TYPE", "GITHUB_REF_NAME") == %w[branch main]

    git("merge-base", "--is-ancestor", "HEAD", "origin/main")
  end

  def git(*arguments)
    output, error, status = Open3.capture3("git", *arguments)
    raise Error, "git #{arguments.join(' ')}: #{error.strip}" unless status.success?

    output
  end

  def tag_commit
    tags = git("tag", "--list", "v#{@spec.version}").strip
    git("rev-parse", "#{tags}^{commit}").strip unless tags.empty?
  end

  def request(path)
    uri = URI("#{HOST}#{path}")
    Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 20) do |http|
      http.get(uri.request_uri)
    end
  end

  def metadata
    response = request("/api/v2/rubygems/inet/versions/#{@spec.version}.json")
    return if response.is_a?(Net::HTTPNotFound)
    raise Error, "RubyGems lookup returned HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    metadata = JSON.parse(response.body)
    raise Error, "RubyGems returned invalid metadata" unless metadata.is_a?(Hash)

    metadata
  rescue JSON::ParserError
    raise Error, "RubyGems returned invalid JSON"
  end

  def publish(decision)
    if decision == :push
      # 不自动重放上传；即使连接中断，服务端也可能已经接受这个版本。
      accepted = @uploader.call(RbConfig.ruby, "-S", "gem", "push", @artifact, "--host", HOST)
      puts "Upload command succeeded: #{accepted == true}; verifying registry and download."
    end
    verify_remote!
    puts "Published and verified #{HOST}/gems/inet/versions/#{@spec.version}"
  end

  def verify_remote!
    12.times do |attempt|
      begin
        published = metadata
        if published
          self.class.decision(published, tag_commit: nil, head: nil, ref_type: "tag",
                                         version: @spec.version.to_s, checksum: @checksum)
          return true if verified_download?
        end
      rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => error
        warn "RubyGems readback pending: #{error.class}"
      end
      sleep 5 if attempt < 11
    end
    raise Error, "Upload outcome is unconfirmed. Check RubyGems SHA256 #{@checksum} before retrying this job."
  end

  def verified_download?
    response = request("/downloads/#{@spec.file_name}")
    return false unless response.is_a?(Net::HTTPSuccess)
    return true if Digest::SHA256.hexdigest(response.body) == @checksum

    raise Error, "Downloaded gem SHA256 differs from CI artifact #{@checksum}"
  end
end

if $PROGRAM_NAME == __FILE__
  abort "Usage: bundle exec ruby script/release.rb prepare|publish PATH.gem" unless ARGV.size == 2
  begin
    Release.new(ARGV.fetch(1)).run(ARGV.fetch(0), prepared: ENV.fetch("PREPARED_DECISION", nil))
  rescue Release::Error => error
    abort "release: #{error.message}"
  end
end
