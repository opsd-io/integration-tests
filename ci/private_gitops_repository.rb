# frozen_string_literal: true

require "base64"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "pathname"
require "securerandom"
require "tmpdir"
require "uri"

module OPSd
  class PrivateGitOpsRepository
    attr_reader :revision, :branch, :ssh_url

    def initialize(repository:, token:, run_id:)
      unless repository.to_s.match?(%r{\A[a-zA-Z0-9][a-zA-Z0-9-]*/[a-zA-Z0-9_.-]+\z}) &&
             !%w[. ..].include?(repository.split("/").last)
        raise "Set OPSD_GITOPS_REPOSITORY to the private test repository in OWNER/REPOSITORY form"
      end
      raise "Missing GitOps publisher token" if token.to_s.empty?
      raise "Invalid GitOps workflow run ID" unless run_id.match?(/\A\d+-\d+\z/)

      @repository = repository
      @token = token
      @branch = "opsd-ci/#{run_id}-#{SecureRandom.hex(6)}"
      @ssh_url = "ssh://git@github.com/#{repository}.git"
      @https_url = "https://github.com/#{repository}.git"
    end

    def verify_private!
      uri = URI("https://api.github.com/repos/#{@repository}")
      request = Net::HTTP::Get.new(uri)
      request["Authorization"] = "Bearer #{@token}"
      request["Accept"] = "application/vnd.github+json"
      response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
        http.request(request)
      end
      raise "Cannot verify the GitOps test repository (HTTP #{response.code})" unless response.is_a?(Net::HTTPSuccess)
      raise "The GitOps test repository must be private" unless JSON.parse(response.body)["visibility"] == "private"

      head = git("ls-remote", @https_url, "HEAD", chdir: Dir.tmpdir, authenticate: true)
      raise "Initialize the GitOps test repository with a default branch and an initial commit" if head.empty?
    end

    def publish(layers:, environment_path:)
      unless environment_path.match?(%r{\A[a-zA-Z0-9_-]+(?:/[a-zA-Z0-9_-]+)*\z})
        raise "Invalid GitOps test environment path"
      end

      Dir.mktmpdir("opsd-gitops-publish-") do |directory|
        destination = Pathname(directory).join(environment_path)
        FileUtils.mkdir_p(destination)
        FileUtils.cp_r(layers, destination)
        git("init", "--initial-branch=main", chdir: directory)
        git("add", "--", environment_path, chdir: directory)
        git("-c", "user.name=OPSd CI", "-c", "user.email=ci@example.test", "-c", "commit.gpgsign=false",
            "commit", "-m", "Add generated OPSd layers", chdir: directory)
        @revision = git("rev-parse", "HEAD", chdir: directory).strip
        # An empty expected value makes the push succeed only if the branch is new.
        git("push", "--force-with-lease=#{ref}:", @https_url, "HEAD:#{ref}", chdir: directory, authenticate: true)
      end
    end

    def remove_branch
      return unless revision

      Dir.mktmpdir("opsd-gitops-cleanup-") do |directory|
        git("init", "--initial-branch=main", chdir: directory)
        remote = git("ls-remote", "--refs", @https_url, ref, chdir: directory, authenticate: true)
        unless remote.empty?
          raise "The GitOps test branch changed after publication" unless remote.split.first == revision

          git("push", "--force-with-lease=#{ref}:#{revision}", @https_url, ":#{ref}", chdir: directory, authenticate: true)
        end
        @revision = nil
      end
    end

    private

    def ref
      "refs/heads/#{branch}"
    end

    def git(*args, chdir:, authenticate: false)
      environment = { "GIT_TERMINAL_PROMPT" => "0", "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" }
      if authenticate
        credential = Base64.strict_encode64("x-access-token:#{@token}")
        environment.merge!(
          "GIT_CONFIG_COUNT" => "2",
          "GIT_CONFIG_KEY_0" => "http.#{@https_url}.extraHeader", "GIT_CONFIG_VALUE_0" => "Authorization: Basic #{credential}",
          "GIT_CONFIG_KEY_1" => "http.followRedirects", "GIT_CONFIG_VALUE_1" => "false",
          "GIT_TRACE" => nil, "GIT_TRACE_CURL" => nil, "GIT_CURL_VERBOSE" => nil, "GIT_TRACE2_EVENT" => nil
        )
      end

      stdout, _stderr, status = Open3.capture3(environment, "git", *args, chdir:)
      raise "Git #{args.first} failed for the GitOps test branch (exit #{status.exitstatus})" unless status.success?

      stdout
    end
  end
end
