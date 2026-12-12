# frozen_string_literal: true

require "minitest/autorun"
require_relative "../fastlane/lib/sdk_release"

class SDKReleaseTest < Minitest::Test
  VERSION = "1.2.3"
  SDK_VERSION = "5.2.11"

  # Simulates Git, CocoaPods and Xcode without executing any external command.
  class Commands
    attr_reader :calls, :partial_specs_path
    attr_accessor :existing_tag, :provenance, :fail_target, :wrong_version, :existing_spec, :wrong_runtime,
                  :sdk_version, :core_selected, :sdk_published, :missing_sdk_tag, :main_version,
                  :tag_dependency, :fail_lint, :fail_push, :fail_resolve, :sdk_index_spec,
                  :sdk_tag_version, :missing_lock, :trunk_push_error, :specs_clone_failures, :fail_tag_listing_for
    attr_reader :examples_at_update, :remote_tags, :extra_specs, :download_attempts, :download_failures

    def initialize(env)
      @env, @calls = env, []
      @provenance = "HXSDK-Source-SHA: #{'a' * 40}"
      @sdk_published = true
      @sdk_version = SDK_VERSION
      @main_version = "1.0.0"
      @roots = {}
      @examples_at_update = []
      @remote_tags = {}
      @extra_specs = []
      @download_attempts = []
      @download_failures = {}
    end

    def run(*args, chdir: nil)
      @calls << args
      if args[0..1] == %w[git clone]
        destination = args.last
        FileUtils.mkdir_p(destination)
        if destination.end_with?("/source")
          @roots[destination] = "source"
          path = File.join(destination, "HXSDK/Classes/Public")
          FileUtils.mkdir_p(path)
          File.write(File.join(path, "HXSDK.m"), "+ (NSString *)getSDKVersion { return @\"#{wrong_runtime || sdk_version}\"; }")
          FileUtils.mkdir_p(File.join(destination, "Example"))
        else
          name = File.basename(destination)
          @roots[destination] = name
          tagged = args.include?("--no-checkout")
          version = if tagged
                      name == "HXSDK" ? (sdk_tag_version || sdk_version) : (wrong_version || VERSION)
                    else
                      main_version
                    end
          repo = SDKRelease::PROJECTS.fetch(name).first
          dependency = tagged ? (tag_dependency || "~> #{sdk_version}") : "~> 5.2.9"
          File.write(File.join(destination, "#{name}.podspec"), "s.name = '#{name}'\ns.version = '#{version}'\ns.source = 'https://gitee.com/#{repo}.git'\ns.dependency 'HXSDK', '#{dependency}'\n")
          File.write(File.join(destination, "README.md"), "pod 'HXSDK', '0.0.1'\nHXSDK ~> 5.2.9\n")
          example = name == "HXSDK" ? "HXSDK-iOS-Example" : SDKRelease::AdapterRelease::EXAMPLES.fetch(name)
          FileUtils.mkdir_p(File.join(destination, example))
          File.write(File.join(destination, example, "Podfile"), "source 'https://cdn.cocoapods.org/'\ntarget 'Example' do\n  pod '#{name}', :path => '../../old-name'\n  pod 'HXSDK/UBiX', '~> 5.2.9'\nend\n")
        end
      elsif args.first == "git" && args.include?("fetch") && @roots[args[2]] == "HXSDK"
        raise SDKRelease::Error, "missing SDK tag" if missing_sdk_tag

        SDKRelease.update_version(File.join(args[2], "HXSDK.podspec"), sdk_tag_version || args.last.delete_prefix("refs/tags/"))
      elsif args.first == "git" && args.include?("push") && fail_push
        raise SDKRelease::Error, "atomic push rejected"
      elsif args.first == "bash"
        FileUtils.mkdir_p(File.join(args[3], "HXSDK.framework"))
        File.write(File.join(args[3], "HXSDK.framework/HXSDK"), "fake binary")
      elsif args[0..4] == %w[bundle exec pod repo push]
        raise SDKRelease::Error, "Specs rejected" if fail_target == "specs"
        install_spec(parse_spec(File.join(chdir, args[6])))
      elsif args[0..4] == %w[bundle exec pod trunk push]
        raise SDKRelease::Error, trunk_push_error if trunk_push_error
        raise SDKRelease::Error, "Trunk read-only" if fail_target == "trunk"
      elsif args[0..3] == %w[bundle exec pod update]
        raise SDKRelease::Error, "dependency resolution failed" if fail_resolve
        @examples_at_update << File.read(File.join(chdir, "Podfile"))
        File.write(File.join(chdir, "Podfile.lock"), "# resolved example") unless missing_lock
      elsif args[0..3] == %w[bundle exec pod install] && chdir.end_with?("/HXSDK-iOS-Example")
        File.write(File.join(chdir, "Podfile.lock"), "# resolved example")
      elsif args[0..4] == %w[bundle exec pod lib lint]
        raise SDKRelease::Error, "lint failed" if fail_lint == true || args[5] == "#{fail_lint}.podspec"
      end
      true
    end

    def capture(*args, chdir: nil, env: {})
      if args[0..3] == %w[bundle exec pod update] || args[0..4] == %w[bundle exec pod lib lint]
        curl_config = env["CURL_HOME"] && File.read(File.join(env.fetch("CURL_HOME"), ".curlrc"))
        step = args.fetch(3)
        @download_attempts << [step, curl_config]
        if (failure = download_failures[step]&.shift)
          @calls << args
          raise SDKRelease::Error, failure
        end

        run(*args, chdir: chdir)
        return "Installed VendorDownload from https://example.invalid/private.zip"
      end

      @calls << args
      if args[0..3] == %w[git ls-remote --tags --refs]
        repo = args.last
        raise SDKRelease::Error, "git tag lookup failed" if repo == fail_tag_listing_for

        return remote_tags.fetch(repo, []).map { |tag| "#{'b' * 40}\trefs/tags/#{tag}" }.join("\n")
      end
      if args[0..4] == %w[bundle exec pod repo add]
        @specs = File.join(@env.fetch("CP_HOME_DIR"), "repos", args[5])
        raise SDKRelease::Error, "destination already exists" if File.exist?(@specs)

        FileUtils.mkdir_p(@specs)
        if (failure = specs_clone_failures&.shift)
          @partial_specs_path = @specs
          raise SDKRelease::Error, "命令执行失败: bundle\n#{failure}"
        end
        install_spec(sdk_index_spec || spec("HXSDK", sdk_version)) if sdk_published && !core_selected
        install_spec(existing_spec) if existing_spec
        extra_specs.each { |spec| install_spec(spec) }
        return "Cloning spec repo"
      end
      if args[0..4] == %w[bundle exec pod ipc spec]
        return JSON.generate(parse_spec(args.last))
      end
      return provenance if args.include?("log")
      return "a" * 40 if args.include?("rev-parse") && args[2].end_with?("/source") && args.last == "HEAD"
      return "c" * 40 if args.include?("rev-parse") && args[2].include?("/dependency/")

      "b" * 40
    end

    def spec(name, version)
      result = { "name" => name, "version" => version, "source" => { "git" => "https://gitee.com/#{SDKRelease::PROJECTS.fetch(name).first}.git", "tag" => version } }
      result["dependencies"] = { "HXSDK" => ["~> #{sdk_version}"] } unless name == "HXSDK"
      result
    end

    def parse_spec(path)
      content = File.read(path)
      return JSON.parse(content) if path.end_with?(".json")

      name = content[/s.name = '([^']+)'/, 1]
      version = content[/s.version = '([^']+)'/, 1]
      result = spec(name, version)
      result["source"]["git"] = content[/s.source = '([^']+)'/, 1]
      result["dependencies"] = { "HXSDK" => [content[/s.dependency 'HXSDK', '([^']+)'/, 1]] } unless name == "HXSDK"
      result
    end

    def install_spec(value)
      path = File.join(@specs, value.fetch("name"), value.fetch("version"))
      FileUtils.mkdir_p(path)
      File.write(File.join(path, "#{value.fetch('name')}.podspec.json"), JSON.generate(value))
    end

    def tag_exists?(repo, _version)
      existing_tag == true || Array(existing_tag).include?(SDKRelease::PROJECTS.find { |_, value| repo.include?(value.first) }&.first)
    end
  end

  def setup
    @dir = Dir.mktmpdir("sdk-release-test-")
    @env = { "CP_HOME_DIR" => File.join(@dir, "cp"), "SDK_OUTPUT_DIR" => File.join(@dir, "output"), "COCOAPODS_TRUNK_TOKEN" => "test-token" }
    @commands = Commands.new(@env)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def request(**options)
    SDKRelease::Request.new({ project: "HXGMAdapter", version: VERSION, hx_sdk_version: SDK_VERSION, target: "both" }.merge(options), {})
  end

  def runner(req = request, registry: nil, trunk_confirmation: ->(*) { nil }, cdn_ready: ->(*) { true }, sleeper: ->(_) {})
    @commands.sdk_version = req.sdk_version || SDK_VERSION
    @commands.core_selected = req.versions.key?("HXSDK")
    registry ||= ->(name, version) { @commands.spec(name, version) if name == "HXSDK" && !@commands.core_selected }
    SDKRelease::Runner.new(req, commands: @commands, env: @env, registry: registry,
                          trunk_confirmation: trunk_confirmation, sleeper: sleeper, cdn_ready: cdn_ready)
  end

  def results
    JSON.parse(File.read(File.join(@env.fetch("SDK_OUTPUT_DIR"), "results.json")))
  end

  def project_repo(name = "HXGMAdapter")
    "https://gitee.com/#{SDKRelease::PROJECTS.fetch(name).first}.git"
  end

  def spec(name = "HXGMAdapter")
    @commands.spec(name, VERSION)
  end

  def test_defaults_and_independent_versions
    assert request.dry_run
    assert_equal "specs", request(target: nil).target
    env = SDKRelease::PROJECTS.values.to_h { |_, key| [key, VERSION] }.merge("SDK_PROJECT" => "all")
    assert_equal SDKRelease::PROJECTS.keys, SDKRelease::Request.new({}, env).versions.keys
    env.delete("GM_VERSION")
    req = SDKRelease::Request.new({}, env)
    assert_equal SDKRelease::PROJECTS.keys - ["HXGMAdapter"], req.versions.keys
    assert_equal ["HXGMAdapter"], req.skipped_projects
    env.delete("HXSDK_VERSION")
    assert_raises(SDKRelease::Error) { SDKRelease::Request.new({}, env) }
  end

  def test_rejects_unknown_project_invalid_version_target_and_boolean
    [{ project: "other" }, { version: "v1.2.3" }, { version: "1.2.3; touch x" }, { target: "trunk" }, { dry_run: "yes" }].each do |options|
      assert_raises(SDKRelease::Error) { request(**options) }
    end
  end

  def test_update_only_release_version
    path = File.join(@dir, "SDK.podspec")
    File.write(path, "s.version = '1.0.0'\ns.dependency 'HXSDK', '~> 5.2.9'\n")
    SDKRelease.update_version(path, VERSION)
    assert_includes File.read(path), "s.version = '#{VERSION}'"
    assert_includes File.read(path), "'~> 5.2.9'"
    File.write(path, "# no version\n")
    assert_raises(SDKRelease::Error) { SDKRelease.update_version(path, VERSION) }
  end

  def test_adapter_dry_run_does_not_commit_tag_push_or_publish
    capture_io { runner.run }
    assert_equal %w[dry_run dry_run], results.map { |r| r.fetch("status") }
    refute @commands.calls.any? { |c| c.include?("push") || c.include?("commit") || c.include?("tag") || c.include?("add") && c.first == "git" }
    assert @commands.calls.any? { |c| c.include?("refs/tags/#{SDK_VERSION}") }
  end

  def test_default_target_publishes_to_specs_without_contacting_trunk_or_requiring_a_token
    @env.delete("COCOAPODS_TRUNK_TOKEN")
    registry = ->(*) { flunk "Specs-only must not query Trunk" }
    capture_io { runner(request(target: nil, dry_run: false), registry: registry, trunk_confirmation: registry).run }
    assert_equal ["specs"], results.map { |r| r.fetch("stage") }
    assert_equal ["published"], results.map { |r| r.fetch("status") }
    refute @commands.calls.any? { |args| args[0..4] == %w[bundle exec pod trunk push] }
  end

  def test_partial_success_is_failed_and_preserves_each_target_status
    @commands.fail_target = "trunk"
    capture_io { assert_raises(SDKRelease::Error) { runner(request(dry_run: false)).run } }
    assert_equal %w[published failed], results.map { |r| r.fetch("status") }
    assert_includes results.last.fetch("message"), "Trunk read-only"
    assert_includes results.last.fetch("message"), "未查到 HXGMAdapter #{VERSION}"
  end

  def test_trunk_push_timeout_is_reconciled_when_matching_spec_appears
    @commands.trunk_push_error = "Calling the GitHub commit API timed out"
    lookups = []
    confirmation = lambda do |name, version|
      lookups << [name, version]
      raise Net::ReadTimeout if lookups.size == 1
      next unless lookups.size == 2

      @commands.spec(name, version)
    end

    output, = capture_io do
      runner(request(project: "HXSDK", version: SDK_VERSION, dry_run: false), trunk_confirmation: confirmation).run
    end

    assert_equal %w[published published], results.map { |r| r.fetch("status") }
    assert_includes results.last.fetch("message"), "已发布且内容一致"
    assert_includes output, "| HXSDK | #{SDK_VERSION} | trunk | published |"
    assert_equal Array.new(2, ["HXSDK", SDK_VERSION]), lookups
    assert_equal 1, @commands.calls.count { |args| args[0..4] == %w[bundle exec pod trunk push] }
  end

  def test_trunk_push_timeout_still_fails_when_remote_spec_differs
    @commands.trunk_push_error = "Calling the GitHub commit API timed out"
    confirmation = ->(name, version) { @commands.spec(name, version).merge("summary" => "different") }
    capture_io do
      assert_raises(SDKRelease::Error) { runner(request(dry_run: false), trunk_confirmation: confirmation).run }
    end
    assert_equal %w[published failed], results.map { |r| r.fetch("status") }
    assert_includes results.last.fetch("message"), @commands.trunk_push_error
    assert_includes results.last.fetch("message"), "podspec 内容不同"
    assert_equal 1, @commands.calls.count { |args| args[0..4] == %w[bundle exec pod trunk push] }
  end

  def test_trunk_republishes_immediately_when_version_is_missing
    @commands.trunk_push_error = "Calling the GitHub commit API timed out"
    delays = []
    lookups = 0
    confirmation = lambda do |*|
      lookups += 1
      @commands.trunk_push_error = nil
      nil
    end
    output, = capture_io do
      runner(request(dry_run: false), trunk_confirmation: confirmation, sleeper: ->(delay) { delays << delay }).run
    end
    assert_empty delays
    assert_equal 1, lookups
    assert_equal %w[published published], results.map { |r| r.fetch("status") }
    assert_includes output, "立即重试发布"
    assert_equal 2, @commands.calls.count { |args| args[0..4] == %w[bundle exec pod trunk push] }
  end

  def test_trunk_republication_stops_after_three_missing_confirmations
    @commands.trunk_push_error = "push timed out"
    delays = []
    capture_io do
      assert_raises(SDKRelease::Error) do
        runner(request(dry_run: false), sleeper: ->(delay) { delays << delay }).run
      end
    end
    assert_empty delays
    assert_includes results.last.fetch("message"), "已尝试发布 3 次"
    assert_equal 3, @commands.calls.count { |args| args[0..4] == %w[bundle exec pod trunk push] }
  end

  def test_trunk_push_timeout_still_fails_when_confirmation_is_unavailable
    @commands.trunk_push_error = "Calling the GitHub commit API timed out"
    lookups = 0
    delays = []
    confirmation = ->(*) { lookups += 1; raise SDKRelease::Error, "HTTP 503" }
    capture_io do
      assert_raises(SDKRelease::Error) do
        runner(request(dry_run: false), trunk_confirmation: confirmation, sleeper: ->(delay) { delays << delay }).run
      end
    end
    assert_equal %w[published failed], results.map { |r| r.fetch("status") }
    assert_includes results.last.fetch("message"), @commands.trunk_push_error
    assert_includes results.last.fetch("message"), "HTTP 503"
    assert_includes results.last.fetch("message"), "已复查 3 次"
    assert_equal 3, lookups
    assert_equal [5, 10], delays
    assert_equal 1, @commands.calls.count { |args| args[0..4] == %w[bundle exec pod trunk push] }
  end

  def test_specs_failure_still_attempts_trunk
    @commands.fail_target = "specs"
    capture_io { assert_raises(SDKRelease::Error) { runner(request(dry_run: false)).run } }
    assert_equal %w[failed published], results.map { |r| r.fetch("status") }
  end

  def test_identical_published_versions_are_skipped_on_both_targets
    @commands.existing_spec = spec
    @commands.existing_tag = ["HXGMAdapter"]
    registry = ->(name, version) { name == "HXSDK" ? @commands.spec(name, version) : spec }
    capture_io { runner(request(dry_run: false), registry: registry).run }
    assert_equal %w[already_published already_published], results.map { |r| r.fetch("status") }
    refute @commands.calls.any? { |c| c.include?("push") }
  end

  def test_different_published_spec_is_never_overwritten
    @commands.existing_spec = spec.merge("summary" => "different")
    @commands.existing_tag = ["HXGMAdapter"]
    capture_io { assert_raises(SDKRelease::Error) { runner(request(target: "specs", dry_run: false)).run } }
    assert_equal "failed", results.first.fetch("status")
    refute @commands.calls.any? { |c| c.include?("push") }
  end

  def test_registry_network_error_is_not_treated_as_a_missing_version
    registry = ->(name, version) { raise SDKRelease::Error, "timeout" unless name == "HXSDK"; @commands.spec(name, version) }
    capture_io { assert_raises(SDKRelease::Error) { runner(request(dry_run: false), registry: registry).run } }
    assert_equal "timeout", results.last.fetch("message")
    refute @commands.calls.any? { |c| c.include?("trunk") && c.include?("push") }
  end

  def test_wrong_tag_version_fails_before_any_publication
    @commands.existing_tag = ["HXGMAdapter"]
    @commands.wrong_version = "0.0.1"
    capture_io { assert_raises(SDKRelease::Error) { runner.run } }
    assert_equal "prepare", results.first.fetch("stage")
    refute @commands.calls.any? { |c| c.include?("lint") || c.include?("push") }
  end

  def test_core_build_dry_run_updates_artifact_without_pushing
    capture_io { runner(request(project: "HXSDK")).run }
    assert File.file?(File.join(@env.fetch("SDK_OUTPUT_DIR"), "HXSDK.framework/HXSDK"))
    assert_equal %w[dry_run dry_run], results.map { |r| r.fetch("status") }
    refute @commands.calls.any? { |c| c.include?("commit") || c.include?("push") || c.include?("tag") }
  end

  def test_core_publication_pushes_atomic_refs_and_records_source_commit
    capture_io { runner(request(project: "HXSDK", dry_run: false, target: "specs")).run }
    commit = @commands.calls.find { |c| c.include?("commit") }
    assert_includes commit.last, "HXSDK-Source-SHA: #{'a' * 40}"
    push = @commands.calls.find { |c| c.first == "git" && c.include?("push") }
    assert_includes push, "--atomic"
    assert_includes push, "refs/tags/#{VERSION}"
    staged = @commands.calls.find { |c| c.first == "git" && c.include?("add") }
    assert_includes staged, "HXSDK-iOS-Example/Podfile.lock"
  end

  def test_existing_core_tag_must_match_source_and_is_not_rebuilt
    @commands.existing_tag = true
    capture_io { runner(request(project: "HXSDK")).run }
    refute @commands.calls.any? { |c| c.first == "bash" || c.include?("commit") }
    @commands.provenance = "HXSDK-Source-SHA: unknown"
    capture_io { assert_raises(SDKRelease::Error) { runner(request(project: "HXSDK")).run } }
    assert_equal "failed", results.first.fetch("status")
  end

  def test_wrong_runtime_version_blocks_core_before_build
    @commands.wrong_runtime = "0.0.0"
    capture_io { assert_raises(SDKRelease::Error) { runner(request(project: "HXSDK")).run } }
    refute @commands.calls.any? { |c| c.first == "bash" || c.include?("push") }
  end

  def test_specs_setup_retries_ssl_timeout_then_runs_release
    @commands.specs_clone_failures = ["fatal: unable to access Specs: SSL connection timeout"]
    delays = []
    output, = capture_io { runner(sleeper: ->(delay) { delays << delay }).run }

    assert_equal [5], delays
    assert_includes output, "SSL connection timeout"
    assert_equal %w[dry_run dry_run], results.map { |row| row.fetch("status") }
  end

  def test_specs_setup_stops_after_three_network_failures_and_keeps_the_cause
    @commands.specs_clone_failures = Array.new(3, "fatal: unable to access Specs: SSL connection timeout")
    delays = []
    capture_io do
      assert_raises(SDKRelease::Error) { runner(sleeper: ->(delay) { delays << delay }).run }
    end

    assert_equal [5, 15], delays
    assert_equal %w[failed blocked], results.map { |row| row.fetch("status") }
    assert_includes results.first.fetch("message"), "SSL connection timeout"
    refute File.exist?(@commands.partial_specs_path)
    assert_no_git_writes
  end

  def test_specs_setup_does_not_retry_authentication_failure
    @commands.specs_clone_failures = ["fatal: Authentication failed"]
    capture_io do
      assert_raises(SDKRelease::Error) { runner(sleeper: ->(_) { flunk "unexpected retry" }).run }
    end
    assert_includes results.first.fetch("message"), "Authentication failed"
  end

  def test_missing_trunk_token_fails_before_preparing_release
    @env.delete("COCOAPODS_TRUNK_TOKEN")
    capture_io { assert_raises(SDKRelease::Error) { runner(request(dry_run: false)).run } }
    assert_empty @commands.calls
  end

  def batch_request
    env = SDKRelease::PROJECTS.values.to_h { |_, key| [key, VERSION] }.merge("SDK_PROJECT" => "all")
    SDKRelease::Request.new({ target: "both" }, env)
  end

  def test_batch_builds_core_first_and_lints_adapters_with_the_new_core
    capture_io { runner(batch_request).run }
    assert_equal SDKRelease::PROJECTS.keys, results.map { |r| r.fetch("project") }.uniq
    assert_equal 10, results.size
    included = @commands.calls.select { |c| c.any? { |arg| arg.start_with?("--include-podspecs=") } }
    assert_equal 4, included.size
    refute @commands.calls.any? { |c| c.include?("commit") || c.include?("push") }
  end

  def test_failed_core_blocks_batch_adapters
    @commands.wrong_runtime = "0.0.0"
    capture_io { assert_raises(SDKRelease::Error) { runner(batch_request).run } }
    assert_equal ["failed", *Array.new(4, "blocked")], results.map { |r| r.fetch("status") }
  end

  def assert_no_git_writes
    refute @commands.calls.any? { |c| c.first == "git" && (c & %w[add commit tag push]).any? }
  end

  def test_adapter_defaults_to_latest_but_core_publish_requires_a_version
    assert_nil request(hx_sdk_version: nil).sdk_version
    assert_nil request(hx_sdk_version: "").sdk_version
    assert_raises(SDKRelease::Error) { request(hx_sdk_version: "v5.2.11") }
    assert_equal SDK_VERSION, request.sdk_version
    %w[HXSDK all].each do |project|
      assert_raises(SDKRelease::Error) { SDKRelease::Request.new({ project: project }, {}) }
      assert_equal SDK_VERSION, SDKRelease::Request.new({ project: project, hx_sdk_version: SDK_VERSION }, {}).sdk_version
    end
  end

  def test_adapters_share_the_latest_hxsdk_published_to_both_targets
    @commands.remote_tags[project_repo("HXSDK")] = %w[5.2.9 5.2.10 5.2.11 5.2.12 9.0.0-beta.1 v9.0.0]
    @commands.extra_specs.concat(%w[5.2.9 5.2.10 9.0.0 9.0.0-beta.1].map { |version| @commands.spec("HXSDK", version) })
    @env["GITHUB_STEP_SUMMARY"] = File.join(@dir, "summary.md")
    req = SDKRelease::Request.new({ project: "adapters", taku_version: VERSION, gm_version: "auto", target: "both", dry_run: false }, {})
    lookups = []
    trunk = lambda do |name, version|
      lookups << [name, version]
      @commands.spec(name, version) unless version == SDK_VERSION
    end
    cdn_lookups = []
    cdn_ready = ->(name, version) { cdn_lookups << [name, version]; true }

    output, = capture_io { runner(req, trunk_confirmation: trunk, cdn_ready: cdn_ready).run }

    assert_includes output, "适配器引用 HXSDK 5.2.10"
    assert_includes File.read(@env.fetch("GITHUB_STEP_SUMMARY")), "HXSDK 依赖版本 `5.2.10`"
    assert_equal [["HXSDK", SDK_VERSION], ["HXSDK", "5.2.10"]], lookups
    assert_equal [["HXSDK", "5.2.10"]], cdn_lookups
    assert_equal ["refs/tags/5.2.10"], @commands.calls.select { |args| args.include?("fetch") }.map(&:last)
    published = results.select { |row| row.fetch("status") == "published" }
    assert_equal ["HXTakuAdapter", "HXGMAdapter"], published.map { |row| row.fetch("project") }.uniq
    assert_equal ["5.2.10"], published.map { |row| row.fetch("sdk_version") }.uniq
    commits = @commands.calls.select { |args| args.first == "git" && args.include?("commit") }
    assert_equal 2, commits.count { |args| args.last.include?("HXSDK-Dependency-Tag: 5.2.10") }
    assert_equal 2, @commands.examples_at_update.count { |podfile| podfile.include?("~> 5.2.10") }
  end

  def test_specs_only_uses_latest_tag_published_to_gitee_without_querying_trunk
    @commands.remote_tags[project_repo("HXSDK")] = %w[5.2.11 5.3.0]
    @commands.extra_specs << @commands.spec("HXSDK", "5.3.0")
    req = request(hx_sdk_version: nil, target: nil)
    trunk = ->(*) { flunk "Specs-only must not query Trunk" }

    capture_io { runner(req, registry: trunk, trunk_confirmation: trunk).run }

    assert_equal [["specs", "5.3.0", "dry_run"]], results.map { |row| row.values_at("stage", "sdk_version", "status") }
    assert_no_git_writes
  end

  def test_latest_sdk_is_required_on_all_selected_targets_before_preparing_adapters
    @commands.remote_tags[project_repo("HXSDK")] = [SDK_VERSION]

    capture_io { assert_raises(SDKRelease::Error) { runner(request(hx_sdk_version: nil)).run } }

    assert_includes results.first.fetch("message"), "找不到已发布到 Specs 和 Trunk"
    assert_equal "blocked", results.last.fetch("status")
    assert_empty @commands.examples_at_update
    assert_no_git_writes
  end

  def test_latest_sdk_lookup_aborts_on_trunk_error_or_inconsistent_spec
    @commands.remote_tags[project_repo("HXSDK")] = %w[5.2.10 5.2.11]
    @commands.extra_specs << @commands.spec("HXSDK", "5.2.10")
    trunk_error = ->(*) { raise SDKRelease::Error, "Trunk HTTP 503" }
    inconsistent = ->(name, version) { @commands.spec(name, version).merge("summary" => "different") }

    [[trunk_error, "Trunk HTTP 503"], [inconsistent, "禁止覆盖"]].each do |trunk, message|
      capture_io { assert_raises(SDKRelease::Error) { runner(request(hx_sdk_version: nil), trunk_confirmation: trunk).run } }
      assert_includes results.first.fetch("message"), message
    end
    assert_empty @commands.examples_at_update
    assert_no_git_writes
  end

  def test_explicit_sdk_is_used_for_retries_even_when_cdn_has_not_indexed_it
    @commands.remote_tags[project_repo("HXSDK")] = %w[5.2.11 5.3.0]
    trunk = ->(name, version) { @commands.spec(name, version) if name == "HXSDK" }

    capture_io { runner(request, registry: ->(*) { nil }, trunk_confirmation: trunk).run }

    assert_equal [SDK_VERSION], results.map { |row| row.fetch("sdk_version") }.uniq
    refute @commands.calls.any? { |args| args[0..1] == %w[git ls-remote] }
  end

  def test_adapters_batch_skips_missing_version_and_releases_the_three_selected_adapters
    env = { "SDK_PROJECT" => "adapters", "HXSDK_VERSION" => SDK_VERSION, "SDK_DRY_RUN" => "false",
            "POD_TARGET" => "both", "TAKU_VERSION" => "auto", "TOBID_VERSION" => VERSION, "TOBID_NEW_VERSION" => "auto", "GM_VERSION" => "" }
    req = SDKRelease::Request.new({}, env)
    assert_equal SDK_VERSION, req.sdk_version
    @commands.remote_tags[project_repo("HXTakuAdapter")] = ["1.5.4"]
    @commands.remote_tags[project_repo("HXToBidAdapterNew")] = ["2.5.9"]

    capture_io { runner(req).run }

    pushes = @commands.calls.select { |args| args[0..4] == %w[bundle exec pod trunk push] }
    assert_equal %w[HXTakuAdapter.podspec HXToBidAdapter.podspec HXToBidAdapterNew.podspec], pushes.map { |args| args[5] }
    published = results.select { |row| row.fetch("status") == "published" }
    assert_equal %w[1.5.5 1.5.5 1.2.3 1.2.3 2.5.10 2.5.10], published.map { |row| row.fetch("version") }
    assert_equal [project_repo("HXTakuAdapter"), project_repo("HXToBidAdapterNew")],
                 @commands.calls.select { |args| args[0..1] == %w[git ls-remote] }.map(&:last)
    assert_equal [{ "project" => "HXGMAdapter", "version" => "-", "stage" => "prepare",
                    "status" => "skipped", "message" => "未填写适配器版本" }], results.select { |row| row.fetch("project") == "HXGMAdapter" }
    refute @commands.calls.flatten.any? { |arg| arg.include?("hxgm-adapter-ios") }
  end

  def test_adapter_batch_rejects_empty_selection_and_invalid_versions
    env = { "SDK_PROJECT" => "adapters", "HXSDK_VERSION" => SDK_VERSION }
    assert_includes assert_raises(SDKRelease::Error) { SDKRelease::Request.new({}, env) }.message, "至少填写一个适配器版本"
    assert_includes assert_raises(SDKRelease::Error) {
      SDKRelease::Request.new({}, env.merge("TAKU_VERSION" => VERSION, "GM_VERSION" => "v1.2.3"))
    }.message, "GM_VERSION"
    assert_includes assert_raises(SDKRelease::Error) { request(project: "HXSDK", version: "auto") }.message, "HXSDK_VERSION"
    assert_includes assert_raises(SDKRelease::Error) { request(version: "auto", hx_sdk_version: "auto") }.message, "HXSDK tag"
  end

  def test_single_adapter_with_blank_input_dry_runs_the_next_main_patch
    @commands.main_version = "1.5.9"
    @commands.remote_tags[project_repo] = %w[1.5.8 v99.0.0 99.0.0-beta.1]
    @env["GITHUB_STEP_SUMMARY"] = File.join(@dir, "summary.md")
    req = SDKRelease::Request.new({}, "SDK_PROJECT" => "HXGMAdapter", "HXSDK_VERSION" => SDK_VERSION, "GM_VERSION" => "")

    output, = capture_io { runner(req).run }

    assert_includes output, "HXGMAdapter 自动升版：1.5.10"
    assert_equal ["1.5.10"], results.map { |row| row.fetch("version") }
    assert_equal ["dry_run"], results.map { |row| row.fetch("status") }
    assert_includes File.read(@env.fetch("GITHUB_STEP_SUMMARY")), "| HXGMAdapter | 1.5.10 | specs | dry_run |"
    assert_no_git_writes
    refute @commands.calls.any? { |args| args.include?("push") }
  end

  def test_all_uses_the_numerically_highest_remote_tag_for_auto_after_core
    @commands.remote_tags[project_repo] = %w[2.10.10 2.10.9 2.9.100 v99.0.0 99.0.0-rc.1]
    req = SDKRelease::Request.new({}, "SDK_PROJECT" => "all", "HXSDK_VERSION" => SDK_VERSION, "GM_VERSION" => "auto")

    capture_io { runner(req).run }

    active = results.select { |row| row.fetch("status") == "dry_run" }
    assert_equal %w[HXSDK HXGMAdapter], active.map { |row| row.fetch("project") }
    assert_equal [SDK_VERSION, "2.10.11"], active.map { |row| row.fetch("version") }
    assert_no_git_writes
  end

  def test_auto_release_refuses_github_reruns_but_allows_dry_run_and_explicit_releases
    env = { "SDK_PROJECT" => "HXGMAdapter", "HXSDK_VERSION" => SDK_VERSION, "SDK_DRY_RUN" => "false",
            "GITHUB_RUN_ATTEMPT" => "2" }

    error = assert_raises(SDKRelease::Error) { SDKRelease::Request.new({}, env) }
    assert_includes error.message, "填写上次结果中的适配器和 HXSDK 版本补发"
    assert SDKRelease::Request.new({}, env.merge("SDK_DRY_RUN" => "true", "GM_VERSION" => "auto")).dry_run
    refute SDKRelease::Request.new({}, env.merge("GM_VERSION" => VERSION)).dry_run
    refute SDKRelease::Request.new({}, env.merge("GITHUB_RUN_ATTEMPT" => "1")).dry_run
  end

  def test_auto_release_stops_on_tag_query_failure_and_batch_continues
    @commands.fail_tag_listing_for = project_repo("HXTakuAdapter")
    req = SDKRelease::Request.new({ project: "adapters", hx_sdk_version: SDK_VERSION, taku_version: "auto",
                                    gm_version: VERSION, dry_run: false }, {})

    capture_io { assert_raises(SDKRelease::Error) { runner(req).run } }

    assert_equal({ "project" => "HXTakuAdapter", "version" => "-", "stage" => "prepare", "status" => "failed",
                   "message" => "git tag lookup failed", "sdk_version" => SDK_VERSION }, results.first)
    assert_equal ["HXGMAdapter"], results.select { |row| row.fetch("status") == "published" }.map { |row| row.fetch("project") }.uniq
    assert_equal [project_repo.sub("https://gitee.com/", "git@gitee.com:")],
                 @commands.calls.select { |args| args.include?("--atomic") }.map { |args| args.fetch(5) }
  end

  def test_auto_release_records_the_version_on_atomic_push_failure
    @commands.fail_push = true
    @commands.main_version = "1.5.9"

    capture_io { assert_raises(SDKRelease::Error) { runner(request(version: "auto", dry_run: false)).run } }

    assert_equal %w[1.5.10 push failed], results.first.values_at("version", "stage", "status")
    push = @commands.calls.find { |args| args.include?("--atomic") }
    assert_includes push, "refs/tags/1.5.10"
    refute @commands.calls.any? { |args| args.first == "bundle" && args.include?("push") }
  end

  def test_partial_auto_release_can_be_retried_with_its_explicit_tag
    @commands.main_version = "1.2.2"
    @commands.fail_target = "trunk"
    capture_io { assert_raises(SDKRelease::Error) { runner(request(version: "auto", dry_run: false)).run } }
    assert_equal %w[published failed], results.map { |row| row.fetch("status") }
    version = results.last.fetch("version")
    assert_equal VERSION, version

    @commands.existing_tag = ["HXGMAdapter"]
    @commands.main_version = version
    @commands.existing_spec = spec
    @commands.fail_target = nil
    @commands.calls.clear
    capture_io { runner(request(version: version, dry_run: false)).run }

    assert_equal %w[already_published published], results.map { |row| row.fetch("status") }
    assert_equal [version, version], results.map { |row| row.fetch("version") }
    refute @commands.calls.any? { |args| args[0..1] == %w[git ls-remote] }
    assert_no_git_writes
  end

  def test_adapter_release_orders_resolution_lint_atomic_push_and_publication
    capture_io { runner(request(dry_run: false)).run }
    assert_equal %w[published published], results.map { |r| r.fetch("status") }
    calls = @commands.calls
    resolve = calls.index { |c| c[0..3] == %w[bundle exec pod update] }
    lint = calls.index { |c| c[0..4] == %w[bundle exec pod lib lint] }
    commit = calls.index { |c| c.first == "git" && c.include?("commit") }
    push = calls.index { |c| c.first == "git" && c.include?("push") }
    publish = calls.index { |c| c[0..4] == %w[bundle exec pod repo push] }
    assert resolve < lint && lint < commit && commit < push && push < publish
    assert_includes calls[push], "--atomic"
    assert_includes calls[push], "HEAD:refs/heads/main"
    assert_includes calls[push], "refs/tags/#{VERSION}"
    assert_includes calls[commit].last, "HXSDK-Dependency-Tag: #{SDK_VERSION}"
    assert_includes calls[commit].last, "HXSDK-Dependency-SHA: #{'c' * 40}"
    staged = calls.find { |c| c.first == "git" && c.include?("add") }
    assert_equal ["HXGMAdapter.podspec", "Example/Podfile", "Example/Podfile.lock", "README.md"], staged.drop(staged.index("--") + 1)
    assert_includes calls[resolve], "--no-repo-update"
    assert_includes calls[lint].last, "--include-podspecs="
  end

  def test_adapter_dry_run_resolves_and_validates_without_git_writes
    capture_io { runner.run }
    assert_equal 1, @commands.examples_at_update.size
    example = @commands.examples_at_update.first
    assert_includes example, "pod 'HXGMAdapter', :path => '..'"
    assert_includes example, "pod 'HXSDK/UBiX', '~> #{SDK_VERSION}'"
    assert_includes example, SDKRelease::SPECS_URL
    assert_no_git_writes
  end

  def test_missing_sdk_tag_blocks_before_any_adapter_preparation
    @commands.missing_sdk_tag = true
    capture_io { assert_raises(SDKRelease::Error) { runner.run } }
    assert results.any? { |r| r["message"] == "missing SDK tag" }
    refute @commands.calls.any? { |c| c.first == "git" && c[1] == "clone" && c.last.end_with?("/HXGMAdapter") }
    assert_no_git_writes
  end

  def test_sdk_must_be_published_to_specs
    @commands.sdk_published = false
    capture_io { assert_raises(SDKRelease::Error) { runner.run } }
    assert_includes results.first.fetch("message"), "尚未发布到 Specs"
    assert_no_git_writes
  end

  def test_both_requires_sdk_on_trunk_before_adapter_changes
    capture_io { assert_raises(SDKRelease::Error) { runner(registry: ->(*) { nil }).run } }
    assert_includes results.first.fetch("message"), "尚未发布到 Trunk"
    assert_no_git_writes
  end

  def test_sdk_index_must_match_the_selected_tag
    @commands.sdk_index_spec = @commands.spec("HXSDK", SDK_VERSION).merge("summary" => "different")
    capture_io { assert_raises(SDKRelease::Error) { runner.run } }
    assert_includes results.first.fetch("message"), "禁止覆盖"
    assert_no_git_writes
  end

  def test_sdk_podspec_version_must_match_its_tag
    @commands.sdk_tag_version = "5.2.10"
    capture_io { assert_raises(SDKRelease::Error) { runner.run } }
    assert_includes results.first.fetch("message"), "版本与请求不一致"
    assert_no_git_writes
  end

  def test_new_adapter_version_must_increase
    @commands.main_version = VERSION
    capture_io { assert_raises(SDKRelease::Error) { runner.run } }
    assert_includes results.first.fetch("message"), "新版本必须高于"
    assert_empty @commands.examples_at_update
    assert_no_git_writes
  end

  def test_existing_adapter_tag_with_other_sdk_is_rejected
    @commands.existing_tag = ["HXGMAdapter"]
    @commands.tag_dependency = "~> 5.2.9"
    capture_io { assert_raises(SDKRelease::Error) { runner.run } }
    assert_includes results.first.fetch("message"), "已有 tag 禁止覆盖"
    assert_no_git_writes
  end

  def test_existing_adapter_tag_with_other_sdk_commit_is_rejected
    @commands.existing_tag = ["HXGMAdapter"]
    @commands.provenance = "HXSDK-Dependency-SHA: #{'f' * 40}"
    capture_io { assert_raises(SDKRelease::Error) { runner.run } }
    assert_includes results.first.fetch("message"), "提交与所选 tag 不匹配"
    assert_no_git_writes
  end

  def test_resolution_and_lint_failures_cannot_push_or_publish
    %i[fail_resolve fail_lint].each do |setting|
      @commands.public_send("#{setting}=", true)
      capture_io { assert_raises(SDKRelease::Error) { runner(request(dry_run: false)).run } }
      assert_includes %w[resolve validate], results.first.fetch("stage")
      assert_no_git_writes
      refute @commands.calls.any? { |c| c.include?("push") }
      @commands.public_send("#{setting}=", false)
    end
  end

  def test_download_is_retried_in_resolve_and_lint_before_release
    @commands.download_failures["update"] = [download_error(92, "HTTP/2 stream was not closed cleanly")]
    @commands.download_failures["lib"] = [download_error(18, "end of response with bytes missing")]
    delays = []
    sleeper = ->(delay) { delays << delay; assert_no_git_writes }

    project = SDKRelease::AdapterRelease::EXAMPLES.keys.first
    output, = capture_io { runner(request(project: project, target: "specs", dry_run: false), sleeper: sleeper).run }

    assert_equal [5, 5], delays
    assert_equal [["update", nil], ["update", "http1.1\n"], ["lib", nil], ["lib", "http1.1\n"]], @commands.download_attempts
    assert_includes output, "resolve：依赖下载失败（curl 92）"
    assert_includes output, "validate：依赖下载失败（curl 18）"
    refute_match(/VendorDownload|example\.invalid/, output)
    assert_equal ["published"], results.map { |result| result.fetch("status") }
  end

  def test_download_reports_last_error_after_three_attempts
    @commands.download_failures["update"] = [download_error(92, "stream reset"), download_error(56, "Connection reset by peer"),
                                               download_error(28, "Operation timed out")]
    delays = []

    output, = capture_io do
      assert_raises(SDKRelease::Error) { runner(request(dry_run: false), sleeper: ->(delay) { delays << delay }).run }
    end

    assert_equal [5, 15], delays
    assert_equal [["update", nil], ["update", "http1.1\n"], ["update", "http1.1\n"]], @commands.download_attempts
    result = results.first
    assert_equal %w[resolve failed], result.values_at("stage", "status")
    assert_includes result.fetch("message"), "依赖下载失败（curl 28）（第 3 次）"
    assert_includes output, result.fetch("message")
    refute_match(/VendorDownload|example\.invalid/, output + result.fetch("message"))
    assert_no_git_writes
    refute @commands.calls.any? { |args| args.include?("push") }
  end

  def test_adapter_retry_stops_on_permanent_failures
    failures = { "Could not find compatible versions for VendorDownload" => "CocoaPods 命令失败",
                 download_error(22, "The requested URL returned error: 404") => "依赖下载失败（curl 22）" }
    failures.each do |failure, message|
      @commands.download_attempts.clear
      @commands.download_failures["lib"] = [failure]
      output, = capture_io do
        assert_raises(SDKRelease::Error) { runner(request(dry_run: false), sleeper: ->(*) { flunk "unexpected retry" }).run }
      end
      assert_equal [["update", nil], ["lib", nil]], @commands.download_attempts
      assert_includes results.first.fetch("message"), message
      refute_match(/VendorDownload|example\.invalid/, output + results.first.fetch("message"))
      assert_no_git_writes
    end
  end

  def test_adapter_retry_stops_when_transient_failure_turns_permanent
    @commands.download_failures["update"] = [download_error(92, "stream reset"), download_error(22, "HTTP 404")]
    delays = []
    capture_io do
      assert_raises(SDKRelease::Error) { runner(request(dry_run: false), sleeper: ->(delay) { delays << delay }).run }
    end
    assert_equal [5], delays
    assert_includes results.first.fetch("message"), "curl 22"
    assert_no_git_writes
  end

  def download_error(code, detail)
    "Downloading dependencies\nInstalling VendorDownload\n[!] Error installing VendorDownload\n[!] /usr/bin/curl https://example.invalid/private.zip\ncurl: (#{code}) #{detail}"
  end

  def test_rejected_git_push_prevents_pod_publication
    @commands.fail_push = true
    capture_io { assert_raises(SDKRelease::Error) { runner(request(dry_run: false)).run } }
    assert_equal "push", results.first.fetch("stage")
    refute @commands.calls.any? { |c| c.first == "bundle" && c.include?("push") }
  end

  def test_missing_generated_lockfile_blocks_release
    @commands.missing_lock = true
    capture_io { assert_raises(SDKRelease::Error) { runner(request(dry_run: false)).run } }
    assert_equal "resolve", results.first.fetch("stage")
    assert_includes results.first.fetch("message"), "未生成 Podfile.lock"
    assert_no_git_writes
  end

  def test_trunk_push_clones_specs_only_while_sdk_is_missing_from_cdn
    versions = SDKRelease::PROJECTS.values.to_h { |_, key| [key, VERSION] }.merge("HXSDK_VERSION" => SDK_VERSION)
    req = SDKRelease::Request.new({ project: "all", target: "both", dry_run: false }, versions)
    lookups = []
    cdn_ready = lambda do |name, version|
      lookups << [name, version]
      lookups.size > 1
    end

    capture_io { runner(req, cdn_ready: cdn_ready).run }

    pushes = @commands.calls.select { |args| args[0..4] == %w[bundle exec pod trunk push] }
    assert_equal SDKRelease::PROJECTS.keys.map { |name| "#{name}.podspec" }, pushes.map { |args| args[5] }
    assert_equal ["HXTakuAdapter.podspec"], pushes.filter_map { |args| args[5] if args.include?("--synchronous") }
    assert_equal [["HXSDK", SDK_VERSION], ["HXSDK", SDK_VERSION]], lookups
    assert_equal ["published"], results.map { |result| result.fetch("status") }.uniq
  end

  def test_all_mode_blocks_adapters_after_partial_core_publication
    @commands.fail_target = "trunk"
    req = SDKRelease::Request.new({ project: "all", target: "both", dry_run: false }, SDKRelease::PROJECTS.values.to_h { |_, key| [key, VERSION] })
    capture_io { assert_raises(SDKRelease::Error) { runner(req).run } }
    assert_equal ["published", "failed", *Array.new(4, "blocked")], results.map { |r| r.fetch("status") }
    assert_empty @commands.examples_at_update
  end

  def test_adapters_batch_continues_after_one_adapter_fails_validation
    @commands.fail_lint = "HXToBidAdapter"
    env = SDKRelease::PROJECTS.values.to_h { |_, key| [key, VERSION] }.merge("SDK_PROJECT" => "adapters", "HXSDK_VERSION" => SDK_VERSION)
    capture_io { assert_raises(SDKRelease::Error) { runner(SDKRelease::Request.new({}, env)).run } }
    assert_equal ["HXTakuAdapter", "HXToBidAdapter", "HXToBidAdapterNew", "HXGMAdapter"], results.map { |r| r.fetch("project") }.uniq
    assert_equal 1, results.count { |r| r["status"] == "failed" }
    assert_equal 3, results.count { |r| r["status"] == "dry_run" }
    assert_no_git_writes
  end

  def test_podfile_conversion_is_targeted_and_idempotent
    before = <<~PODFILE
      source 'https://cdn.cocoapods.org/'
      target 'Example' do
        pod 'HXToBidAdapterNew', :path => '../../old'
        pod 'HXSDK/UBiX', '~> 5.2.9' # SDK
        pod 'Other', '~> 1.0.0'
        # pod 'HXSDK', '5.0.0'
      end
    PODFILE
    result = SDKRelease::AdapterRelease.update_podfile(before, "HXToBidAdapterNew", SDK_VERSION)
    assert_includes result, "pod 'HXToBidAdapterNew', :path => '..'"
    assert_includes result, "pod 'HXSDK/UBiX', '~> #{SDK_VERSION}' # SDK"
    assert_includes result, "pod 'Other', '~> 1.0.0'"
    assert_includes result, "# pod 'HXSDK', '5.0.0'"
    assert_equal 1, result.scan(SDKRelease::SPECS_URL).size
    assert_equal result, SDKRelease::AdapterRelease.update_podfile(result, "HXToBidAdapterNew", SDK_VERSION)
  end

  def test_unversioned_sdk_and_modern_path_syntax_are_updated
    before = "pod 'HXGMAdapter', path: '../'\npod 'HXSDK/UBiX'\n"
    result = SDKRelease::AdapterRelease.update_podfile(before, "HXGMAdapter", SDK_VERSION)
    assert_includes result, "pod 'HXGMAdapter', :path => '..'"
    assert_includes result, "pod 'HXSDK/UBiX', '~> #{SDK_VERSION}'"
  end

  def test_podfile_rejects_missing_adapter_path_and_external_sdk_override
    assert_raises(SDKRelease::Error) { SDKRelease::AdapterRelease.update_podfile("pod 'HXGMAdapter'\n", "HXGMAdapter", SDK_VERSION) }
    assert_raises(SDKRelease::Error) { SDKRelease::AdapterRelease.update_podfile("pod 'HXGMAdapter', :path => '..'\npod 'HXSDK', :path => 'elsewhere'\n", "HXGMAdapter", SDK_VERSION) }
  end

  def test_preview_restores_podfile_even_after_resolution_failure
    path = File.join(@dir, "Podfile")
    before = "pod 'HXGMAdapter', :path => '..'\npod 'HXSDK/UBiX', '~> #{SDK_VERSION}'\n"
    File.write(path, before)
    assert_raises(SDKRelease::Error) do
      SDKRelease::AdapterRelease.with_preview_sdk(path, "/tmp/new-sdk") do
        assert_includes File.read(path), "pod 'HXSDK', :path => '/tmp/new-sdk'"
        assert_includes File.read(path), "pod 'HXSDK/UBiX', :path => '/tmp/new-sdk'"
        raise SDKRelease::Error, "resolution failed"
      end
    end
    assert_equal before, File.read(path)
  end
end
