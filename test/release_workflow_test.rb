# frozen_string_literal: true

require_relative "test_helper"
require_relative "../script/release"

class ReleaseWorkflowTest < Minitest::Test
  CONTENTS = "candidate bytes"
  GIT_OK = Data.define(:success?).new(true)

  class Success < Net::HTTPOK
    attr_reader :body

    def initialize(body)
      super("1.1", "200", "OK")
      @body = body
    end
  end

  # 每次查询版本信息时取出下一次观察结果，下载始终返回指定的构件。
  class Registry
    def initialize(observations, download)
      @observations = observations
      @download = download
    end

    def start(*)
      yield self
    end

    def get(path)
      return Success.new(@download) if path == "/downloads/inet-#{Inet::VERSION}.gem"
      raise "Unexpected request: #{path}" unless path == "/api/v2/rubygems/inet/versions/#{Inet::VERSION}.json"
      return Net::HTTPNotFound.new("1.1", "404", "Missing") unless @observations.shift == :published

      Success.new(JSON.generate(name: "inet", version: Inet::VERSION, platform: "ruby", yanked: false,
                                sha: Digest::SHA256.hexdigest(CONTENTS)))
    end
  end

  def test_already_published_artifact_only_verifies
    run_workflow(:published, :published, :published)
    assert_equal "published", @decision
    assert_empty @uploads
  end

  def test_published_then_missing_stops_without_uploading
    error = assert_raises(Release::Error) { run_workflow(:published, :missing) }
    assert_match(/unconfirmed/i, error.message)
    assert_equal "published", @decision
    assert_empty @uploads
  end

  def test_already_accepted_between_steps_does_not_upload_again
    run_workflow(:missing, :published, :published)
    assert_equal "push", @decision
    assert_empty @uploads
  end

  def test_uncertain_upload_is_read_back_and_never_replayed
    run_workflow(:missing, :missing, :missing, :published)
    assert_equal "push", @decision
    assert_equal 1, @uploads.size
    assert_equal [RbConfig.ruby, "-S", "gem", "push", @artifact, "--host", Release::HOST], @uploads.first
  end

  def test_unknown_upload_outcome_stops_after_readback
    error = assert_raises(Release::Error) { run_workflow(:missing, :missing) }
    assert_match(/unconfirmed/i, error.message)
    assert_equal 1, @uploads.size
  end

  def test_bad_download_is_a_checksum_conflict
    error = assert_raises(Release::Error) do
      run_workflow(:published, :published, :published, download: "other")
    end
    assert_match(/download.*SHA256/i, error.message)
    assert_empty @uploads
  end

  def test_missing_or_invalid_decision_cannot_authorize_an_upload
    release = Release.new(__FILE__, uploader: ->(*) { flunk "unexpected upload" })
    [nil, "skip", "invalid"].each do |prepared|
      assert_raises(Release::Error) { release.run("publish", prepared: prepared) }
    end
  end

  private

  def run_workflow(*observations, download: CONTENTS)
    registry = Registry.new(observations, download)
    @uploads = []
    Dir.mktmpdir("inet-release-") do |directory|
      Dir.chdir(directory) do
        Dir.mkdir("pkg")
        File.write("CHANGELOG.md", "## #{Inet::VERSION}\n- Test.")
        @artifact = File.expand_path("pkg/inet-#{Inet::VERSION}.gem")
        File.binwrite(@artifact, CONTENTS)
        uploader = lambda do |*arguments|
          @uploads << arguments
          false
        end
        release = Release.new(@artifact, uploader: uploader)
        with_actions(registry) do
          capture_io do
            release.run("prepare")
            outputs = File.readlines(ENV.fetch("GITHUB_OUTPUT"), chomp: true).to_h { |line| line.split("=", 2) }
            @decision = outputs.fetch("decision")
            assert_equal File.basename(@artifact), outputs.fetch("artifact")
            assert_equal "v#{Inet::VERSION}", outputs.fetch("tag")
            release.stub(:sleep, nil) { release.run("publish", prepared: @decision) }
          end
        end
      end
    end
  end

  def with_actions(registry, &)
    env = { "GITHUB_ACTIONS" => "true", "GITHUB_REPOSITORY" => "gatework/inet", "GITHUB_SHA" => "current",
            "GITHUB_REF_TYPE" => "branch", "GITHUB_REF_NAME" => "main", "GITHUB_OUTPUT" => "output" }
    previous = env.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    ENV.update(env)
    git = ->(_exe, command, *) { [command == "rev-parse" ? "current" : "", "", GIT_OK] }
    PackageVerification.stub(:verify, true) do
      Open3.stub(:capture3, git) { Net::HTTP.stub(:start, registry.method(:start), &) }
    end
  ensure
    ENV.update(previous)
  end
end
