# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/release_flutter_ads_hx"

class FlutterAdsRegistryTest < Minitest::Test
  IOS_DIRECTORY = "https://gitee.com/api/v5/repos/hxsdk/hxsdk-specs/contents/HXSDK"
  ANDROID_DIRECTORY = "https://gitee.com/api/v5/repos/hx-sdk-android/hxsdk/contents/maven/com/hx/sdk/hx-sdk"

  def setup
    @responses = {}
    @requests = []
    @registry = FlutterAdsRelease::Registry.new(fetch: lambda do |url|
      @requests << url
      response = @responses.fetch(url)
      raise response if response.is_a?(Exception)

      response
    end)
  end

  def listing(url, branch, names, type: "dir")
    @responses["#{url}?ref=#{branch}"] = JSON.generate(names.map { |name| { name: name, type: type } })
  end

  def ios_release(version, icon_ad: true, tag: "s.version.to_s")
    listing("#{IOS_DIRECTORY}/#{version}", "main", ["HXSDK.podspec"], type: "file")
    url = "https://gitee.com/hxsdk/hxsdk-specs/raw/main/HXSDK/#{version}/HXSDK.podspec"
    @responses[url] = <<~PODSPEC
      Pod::Spec.new do |s|
        s.name = 'HXSDK'
        s.version = '#{version}'
        s.source = { :git => '#{FlutterAdsRelease::IOS_REPO}', :tag => #{tag} }
        #{"s.subspec 'IconAd' do |ss|; end" if icon_ad}
      end
    PODSPEC
  end

  def android_release(version, aar: true)
    files = ["hx-sdk-#{version}.pom"]
    files << "hx-sdk-#{version}.aar" if aar
    listing("#{ANDROID_DIRECTORY}/#{version}", "master", files, type: "file")
  end

  def test_auto_uses_highest_published_stable_version_for_each_platform
    listing(IOS_DIRECTORY, "main", %w[5.2.9 5.2.10 6.0.0-rc.1])
    ios_release("5.2.10")
    listing(ANDROID_DIRECTORY, "master", %w[3.1.9 3.1.10 3.1.11 4.0.0-beta.1])
    android_release("3.1.11", aar: false)
    android_release("3.1.10")

    assert_equal "5.2.10", @registry.ios("auto")
    assert_equal "3.1.10", @registry.android("auto")
    refute @requests.any? { |url| url.include?("rc.1") || url.include?("beta.1") }
  end

  def test_manual_versions_validate_the_specific_releases
    ios_release("5.2.11", tag: "'5.2.11'")
    android_release("3.1.36")
    assert_equal "5.2.11", @registry.ios("5.2.11")
    assert_equal "3.1.36", @registry.android("3.1.36")
    refute_includes @requests, "#{IOS_DIRECTORY}?ref=main"
    refute_includes @requests, "#{ANDROID_DIRECTORY}?ref=master"
  end

  def test_ios_checks_tag_and_icon_ad
    ios_release("5.2.11", icon_ad: false)
    error = assert_raises(FlutterAdsRelease::Error) { @registry.ios("5.2.11") }
    assert_includes error.message, "IconAd"
    ios_release("5.2.11", tag: "'5.2.10'")
    assert_raises(FlutterAdsRelease::Error) { @registry.ios("5.2.11") }
  end

  def test_missing_android_artifact_fails_in_manual_mode
    android_release("3.1.36", aar: false)
    error = assert_raises(FlutterAdsRelease::Error) { @registry.android("3.1.36") }
    assert_includes error.message, "POM 和 AAR"
  end

  def test_lookup_errors_stop_auto_instead_of_falling_back
    listing(ANDROID_DIRECTORY, "master", %w[3.1.9 3.1.10])
    android_release("3.1.9")
    @responses["#{ANDROID_DIRECTORY}/3.1.10?ref=master"] = SDKRelease::Error.new("HTTP 503")

    error = assert_raises(SDKRelease::Error) { @registry.android("auto") }
    assert_includes error.message, "HTTP 503"
    refute_includes @requests, "#{ANDROID_DIRECTORY}/3.1.9?ref=master"
  end
end

class FlutterAdsReleaseTest < Minitest::Test
  class Resolver
    attr_reader :calls

    def initialize
      @calls = []
    end

    def ios(value)
      @calls << [:ios, value]
      value == "auto" ? "5.2.14" : value
    end

    def android(value)
      @calls << [:android, value]
      value == "auto" ? "3.1.38" : value
    end
  end

  class RacingCommands < SDKRelease::Commands
    def initialize(&before_push)
      @before_push = before_push
    end

    def run(*args, **options)
      @before_push.call if args.include?("--atomic")
      super
    end
  end

  def setup
    @dir = Dir.mktmpdir("test-flutter-release-")
    @remote = File.join(@dir, "remote.git")
    @fixture = File.join(@dir, "fixture")
    @parent = File.join(@dir, "HXSDK")
    @submodule = File.join(@parent, "flutter_ads_hx")
    @summary = File.join(@dir, "summary.md")
    @commands = SDKRelease::Commands.new
    @registry = Resolver.new
    @env = { "GITHUB_RUN_ID" => "42", "GITHUB_STEP_SUMMARY" => @summary, "HXSDK_ROOT" => @parent }
    command("git", "init", "--quiet", "--bare", "--initial-branch=master", @remote)
    command("git", "init", "--quiet", "--initial-branch=master", @fixture)
    command("git", "-C", @fixture, "config", "user.name", "Fixture")
    command("git", "-C", @fixture, "config", "user.email", "fixture@example.invalid")
    write_fixture
    command("git", "-C", @fixture, "add", ".")
    command("git", "-C", @fixture, "commit", "--quiet", "-m", "fixture")
    %w[1.1.9 1.1.10 8.0.0-beta.1 v9.0.0].each { |tag| command("git", "-C", @fixture, "tag", tag) }
    command("git", "-C", @fixture, "push", "--quiet", "--tags", @remote, "master")
    @initial_commit = remote_git("rev-parse", "master")
    @initial_tags = remote_git("tag", "--list").lines.map(&:strip)
    command("git", "init", "--quiet", "--initial-branch=main", @parent)
    command("git", "-C", @parent, "-c", "protocol.file.allow=always", "submodule", "add", "--quiet", "-b", "master", @remote, "flutter_ads_hx")
    command("git", "-C", @parent, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--quiet", "-m", "add plugin submodule")
    command("git", "-C", @submodule, "switch", "--quiet", "--detach")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_dry_run_reports_release_and_does_not_change_remote
    env = @env.merge("FLUTTER_VERSION" => "", "FLUTTER_IOS_SDK_VERSION" => "5.2.12", "FLUTTER_DRY_RUN" => "true")
    output, = capture_subprocess_io { release(env).run }

    assert_includes output, "Dry run"
    assert_includes File.read(@summary), "| `1.1.11` | `5.2.12` | `3.1.38` |"
    assert_equal [[:ios, "5.2.12"], [:android, "auto"]], @registry.calls
    assert_equal @initial_commit, remote_git("rev-parse", "master")
    assert_equal @initial_tags, remote_git("tag", "--list").lines.map(&:strip)
    assert_empty command("git", "-C", @submodule, "status", "--porcelain")
  end

  def test_publishes_one_annotated_tag_and_rerun_keeps_the_same_release
    env = @env.merge("FLUTTER_ANDROID_SDK_VERSION" => "3.1.36")
    capture_subprocess_io { release(env).run }
    assert_equal [[:ios, "auto"], [:android, "3.1.36"]], @registry.calls
    commit = remote_git("rev-parse", "master")
    refute_equal @initial_commit, commit
    assert_equal commit, remote_git("rev-parse", "refs/tags/1.1.11^{commit}")
    assert_equal "tag", remote_git("cat-file", "-t", "refs/tags/1.1.11")
    assert_equal ["1.1.11"], remote_git("tag", "--list").lines.map(&:strip) - @initial_tags
    assert_includes remote_git("show", "master:pubspec.yaml"), "version: '1.1.11' # release"
    podspec = remote_git("show", "master:ios/flutter_ads_hx.podspec")
    assert_includes podspec, "s.version = '1.1.11'"
    assert_includes podspec, "s.dependency 'HXSDK', '>= 5.2.14'"
    assert_includes podspec, "s.dependency 'HXSDK/IconAd', '>= 5.2.14'"
    gradle = remote_git("show", "master:android/build.gradle")
    assert_includes gradle, "com.hx.sdk:hx-sdk:3.1.36"
    assert_includes gradle, "com.hx.sdk.canary:canary-sdk:2.8.0.1"
    assert_includes remote_git("show", "master:README.md"), "ref: 1.1.11"
    assert_includes remote_git("show", "master:example/pubspec.yaml"), "#   ref: 1.1.11"
    assert_includes remote_git("show", "master:CHANGELOG.md"), "## 1.1.11"
    assert_includes remote_git("show", "-s", "--format=%B", "master"), "Flutter-Release-Run-ID: 42"
    assert_equal @initial_commit, command("git", "-C", @parent, "rev-parse", "HEAD:flutter_ads_hx")

    @registry.calls.clear
    output, = capture_subprocess_io { release(env.merge("GITHUB_RUN_ATTEMPT" => "2")).run }
    assert_includes output, "本次运行的原子推送已完成"
    assert_empty @registry.calls
    assert_equal commit, remote_git("rev-parse", "master")
    assert_equal ["1.1.11"], remote_git("tag", "--list").lines.map(&:strip) - @initial_tags
  end

  def test_manual_flutter_version_is_used_for_the_package_and_tag
    env = @env.merge("FLUTTER_VERSION" => "1.2.0")
    capture_subprocess_io { release(env).run }

    assert_equal ["1.2.0"], remote_git("tag", "--list").lines.map(&:strip) - @initial_tags
    assert_equal remote_git("rev-parse", "master"), remote_git("rev-parse", "refs/tags/1.2.0^{commit}")
    assert_includes remote_git("show", "master:pubspec.yaml"), "version: '1.2.0'"
    assert_includes File.read(@summary), "| `1.2.0` | `5.2.14` | `3.1.38` |"
  end

  def test_manual_flutter_version_rejects_existing_tags_and_lower_versions
    { "1.1.10" => "已存在", "1.1.8" => "高于当前最高版本 1.1.10" }.each do |version, message|
      capture_subprocess_io do
        error = assert_raises(FlutterAdsRelease::Error) { release(@env.merge("FLUTTER_VERSION" => version)).run }
        assert_includes error.message, message
      end
    end

    assert_empty @registry.calls
    assert_equal @initial_commit, remote_git("rev-parse", "master")
    assert_equal @initial_tags, remote_git("tag", "--list").lines.map(&:strip)
  end

  def test_tag_race_rejects_the_atomic_push_and_leaves_master_at_its_original_commit
    racing = RacingCommands.new { remote_git("tag", "1.1.11", @initial_commit) }

    capture_subprocess_io do
      assert_raises(SDKRelease::Error) { release(@env, commands: racing).run }
    end

    assert_equal @initial_commit, remote_git("rev-parse", "master")
    assert_equal @initial_commit, remote_git("rev-parse", "refs/tags/1.1.11^{commit}")
  end

  def test_branch_race_does_not_create_a_tag
    command("git", "-C", @fixture, "commit", "--quiet", "--allow-empty", "-m", "concurrent change")
    racing = RacingCommands.new { command("git", "-C", @fixture, "push", "--quiet", @remote, "master") }

    capture_subprocess_io do
      assert_raises(SDKRelease::Error) { release(@env, commands: racing).run }
    end

    refute_equal @initial_commit, remote_git("rev-parse", "master")
    assert_equal @initial_tags, remote_git("tag", "--list").lines.map(&:strip)
  end

  def test_invalid_input_is_rejected_before_any_lookup
    assert_raises(FlutterAdsRelease::Error) do
      release(@env.merge("FLUTTER_IOS_SDK_VERSION" => "v5.2.11")).run
    end
    error = assert_raises(FlutterAdsRelease::Error) { release(@env.merge("FLUTTER_VERSION" => "8.754231")).run }
    assert_includes error.message, "FLUTTER_VERSION"
    assert_empty @registry.calls
  end

  def test_dirty_existing_submodule_is_left_intact
    lockfile = File.join(@submodule, "example/pubspec.lock")
    File.write(lockfile, "local change\n")

    error = assert_raises(FlutterAdsRelease::Error) { release(@env.merge("FLUTTER_DRY_RUN" => "true")).run }
    assert_includes error.message, "未提交的变更"
    assert_equal "local change\n", File.read(lockfile)
    assert_empty @registry.calls
  end

  private

  def release(env = @env, commands: @commands)
    FlutterAdsRelease::Runner.new(env: env, commands: commands, registry: @registry)
  end

  def command(*args)
    @commands.capture(*args)
  end

  def remote_git(*args)
    command("git", "--git-dir", @remote, *args)
  end

  def write_fixture
    FileUtils.mkdir_p(%w[ios android example].map { |path| File.join(@fixture, path) })
    files = {
      "pubspec.yaml" => "name: flutter_ads_hx\nversion: '1.1.4' # release\n",
      "ios/flutter_ads_hx.podspec" => <<~PODSPEC,
        Pod::Spec.new do |s|
          s.version = '1.1.4'
          s.dependency 'HXSDK', '>= 5.2.12'
          s.dependency 'HXSDK/IconAd', '>= 5.2.12'
        end
      PODSPEC
      "android/build.gradle" => <<~GRADLE,
        dependencies {
          implementation 'com.hx.sdk:hx-sdk:3.1.35'
          implementation 'com.hx.sdk.canary:canary-sdk:2.8.0.1'
        }
      GRADLE
      "README.md" => "      url: https://gitee.com/hx-sdk-android/flutter_ads_hx.git\n      ref: 1.1.4\n",
      "example/pubspec.yaml" => "    #   url: https://gitee.com/hx-sdk-android/flutter_ads_hx.git\n    #   ref: 1.1.4\n",
      "CHANGELOG.md" => "## 1.1.4\n\n* 旧版本\n"
    }
    files.each { |path, body| File.write(File.join(@fixture, path), body) }
  end
end
