# frozen_string_literal: true

require_relative "../fastlane/lib/release_config"
require_relative "../fastlane/lib/sdk_release"

module FlutterAdsRelease
  class Error < StandardError; end

  SUBMODULE = "flutter_ads_hx"
  BRANCH = "master"
  IOS_REPO = "https://gitee.com/hxsdk/hxsdk-ios.git"
  PLATFORM_VERSION = /\d+\.\d+\.\d+/
  VERSION = SDKRelease::VERSION_PATTERN
  AUTO = SDKRelease::AUTO_VERSION
  PODSPEC = "ios/flutter_ads_hx.podspec"
  RELEASE_FILES = %W[pubspec.yaml #{PODSPEC} android/build.gradle README.md example/pubspec.yaml CHANGELOG.md].freeze

  class Registry
    def initialize(fetch: SDKRelease.method(:fetch_https))
      @fetch = fetch
    end

    def ios(requested)
      root = "hxsdk/hxsdk-specs/contents/HXSDK"
      candidates(root, "main", requested).each do |version|
        files = files_at("#{root}/#{version}", "main")
        spec = %w[HXSDK.podspec.json HXSDK.podspec].find { |file| files.include?(file) }
        next unless spec

        url = "https://gitee.com/hxsdk/hxsdk-specs/raw/main/HXSDK/#{version}/#{spec}"
        body = @fetch.call(url)
        raise Error, "Gitee Specs 缺少 HXSDK #{version} 的 podspec 文件" unless body
        raise Error, "HXSDK #{version} 的 podspec 版本、源码 tag 或 IconAd 子模块不符合发布要求" unless valid_ios_spec?(spec, body, version)

        return version
      end
      raise Error, "Gitee Specs 找不到已发布的 iOS HXSDK #{requested}"
    end

    def android(requested)
      root = "hx-sdk-android/hxsdk/contents/maven/com/hx/sdk/hx-sdk"
      candidates(root, "master", requested).each do |version|
        files = files_at("#{root}/#{version}", "master")
        return version if ["hx-sdk-#{version}.pom", "hx-sdk-#{version}.aar"].all? { |file| files.include?(file) }
      end
      raise Error, "Gitee Maven 找不到同时包含 POM 和 AAR 的 Android HXSDK #{requested}"
    end

    private

    def candidates(root, branch, requested)
      return [requested] unless requested == AUTO

      contents(root, branch).filter_map do |entry|
        name = entry.fetch("name")
        name if entry["type"] == "dir" && VERSION.match?(name)
      end.sort_by { |version| Gem::Version.new(version) }.reverse
    end

    def files_at(path, branch)
      contents(path, branch).filter_map { |entry| entry.fetch("name") if entry["type"] == "file" }
    end

    def contents(path, branch)
      body = @fetch.call("https://gitee.com/api/v5/repos/#{path}?ref=#{branch}")
      return [] unless body

      entries = JSON.parse(body)
      unless entries.is_a?(Array) && entries.all? { |entry| entry.is_a?(Hash) && entry["name"].is_a?(String) && entry["type"].is_a?(String) }
        raise Error, "Gitee 目录响应格式错误 (#{path})"
      end

      entries
    end

    def valid_ios_spec?(filename, body, version)
      if filename.end_with?(".json")
        spec = JSON.parse(body)
        return spec["name"] == "HXSDK" && spec["version"] == version && spec.dig("source", "git") == IOS_REPO &&
          spec.dig("source", "tag") == version && Array(spec["subspecs"]).any? { |subspec| subspec["name"] == "IconAd" }
      end

      # Inspect the registry podspec without executing Ruby from a remote response.
      declared_version = body[/^[ \t]*s\.version\s*=\s*(['"])(#{PLATFORM_VERSION})\1[ \t]*$/, 2]
      source = body[/^[ \t]*s\.source\s*=\s*\{([^}]*)\}/m, 1].to_s
      git_url = source[/(?:\bgit:|:git\s*=>)\s*(['"])([^'"]+)\1/, 2]
      tag = source[/(?:\btag:|:tag\s*=>)\s*([^,]+)\s*\z/, 1].to_s.strip
      valid_tag = %W['#{version}' "#{version}" s.version s.version.to_s].include?(tag)
      declared_version == version && git_url == IOS_REPO && valid_tag &&
        body.match?(/^[ \t]*s\.name\s*=\s*(['"])HXSDK\1[ \t]*$/) &&
        body.match?(/^[ \t]*s\.subspec\s+(['"])IconAd\1\s+do\b/)
    end
  end

  class Runner
    def initialize(env: ENV, commands: SDKRelease::Commands.new, registry: Registry.new)
      @env, @commands, @registry = env, commands, registry
    end

    def run
      flutter_input = version_input("FLUTTER_VERSION", allow_blank: true)
      ios_input = version_input("FLUTTER_IOS_SDK_VERSION")
      android_input = version_input("FLUTTER_ANDROID_SDK_VERSION")
      dry_run = @env.fetch("FLUTTER_DRY_RUN", "false")
      raise Error, "dry_run 必须为 true 或 false" unless %w[true false].include?(dry_run)

      @run_id = @env["GITHUB_RUN_ID"]
      if dry_run == "false" && !/\A\d+\z/.match?(@run_id.to_s)
        raise Error, "正式发布需要 GitHub Actions 的 GITHUB_RUN_ID"
      end

      prepare_submodule
      if dry_run == "false" && (previous = published_release)
        return report("已发布（本次运行的原子推送已完成）", *previous)
      end

      version = release_version(flutter_input)
      ios = @registry.ios(ios_input)
      android = @registry.android(android_input)
      Dir.mktmpdir("flutter-ads-release-files-") do |prepared|
        RELEASE_FILES.each do |file|
          destination = File.join(prepared, file)
          FileUtils.mkdir_p(File.dirname(destination))
          FileUtils.cp(File.join(@root, file), destination)
        end
        update_files(prepared, version, ios, android)
        git("--work-tree", prepared, "diff", "--check", "--", *RELEASE_FILES)
        if dry_run == "true"
          report("Dry run", version, ios, android)
        else
          RELEASE_FILES.each { |file| FileUtils.cp(File.join(prepared, file), File.join(@root, file)) }
          publish(version, ios, android)
          report("已发布", version, ios, android)
        end
      end
    end

    private

    def prepare_submodule
      hx_sdk_root = @env.fetch("HXSDK_ROOT") { raise Error, "请设置 HXSDK_ROOT 指向已初始化子模块的 HXSDK 仓库" }
      @root = File.join(File.realpath(hx_sdk_root), SUBMODULE)
      unless File.exist?(File.join(@root, ".git")) && git("rev-parse", "--show-superproject-working-tree", capture: true) == File.dirname(@root)
        raise Error, "请先在 HXSDK 仓库初始化 #{SUBMODULE} 子模块"
      end
      unless git("status", "--porcelain", capture: true).empty?
        raise Error, "#{SUBMODULE} 子模块存在未提交的变更"
      end

      upstream = "refs/remotes/origin/#{BRANCH}"
      git("fetch", "--quiet", "--tags", "origin", "+refs/heads/#{BRANCH}:#{upstream}")
      unless git("rev-parse", "HEAD", capture: true) == git("rev-parse", upstream, capture: true)
        raise Error, "#{SUBMODULE} 子模块未指向最新的 origin/#{BRANCH}"
      end
    end

    def version_input(key, allow_blank: false)
      value = @env.fetch(key, AUTO)
      return AUTO if allow_blank && value.strip.empty?
      raise Error, "#{key} 必须为 auto 或 X.Y.Z" unless value == AUTO || VERSION.match?(value)

      value
    end

    def git(*args, capture: false)
      @commands.public_send(capture ? :capture : :run, "git", "-C", @root, *args)
    end

    def release_version(requested)
      pubspec = CentralRelease.load_pubspec(@root)
      current = pubspec.fetch("version", "")
      unless pubspec["name"] == "flutter_ads_hx" && VERSION.match?(current.to_s)
        raise Error, "目标 pubspec.yaml 必须为 flutter_ads_hx，且版本格式为 X.Y.Z"
      end

      tags = git("tag", "--list", capture: true).lines.map(&:strip).grep(VERSION)
      latest = [current, *tags].max_by { |version| Gem::Version.new(version) }
      if requested != AUTO
        raise Error, "Flutter tag #{requested} 已存在" if tags.include?(requested)
        unless Gem::Version.new(requested) > Gem::Version.new(latest)
          raise Error, "指定的 Flutter 版本必须高于当前最高版本 #{latest}"
        end
        return requested
      end

      major, minor, patch = latest.split(".").map(&:to_i)
      [major, minor, patch + 1].join(".")
    end

    def update_files(root, version, ios, android)
      pubspec_path = File.join(root, "pubspec.yaml")
      current = CentralRelease.load_pubspec(root).fetch("version")
      pubspec = File.read(pubspec_path)
      replace!(pubspec, /^(version:[ \t]*)(['"]?)#{Regexp.escape(current)}\2(?=[ \t]*(?:#.*)?$)/, "pubspec.yaml 的版本") do |match|
        "#{match[1]}#{match[2]}#{version}#{match[2]}"
      end
      File.write(pubspec_path, pubspec)

      podspec_path = File.join(root, PODSPEC)
      podspec = File.read(podspec_path)
      unless podspec.match?(/^[ \t]*s\.version\s*=\s*(['"])#{Regexp.escape(current)}\1[ \t]*$/)
        raise Error, "插件 podspec 与 pubspec.yaml 当前版本不一致"
      end
      %w[HXSDK HXSDK/IconAd].each do |name|
        pattern = /^([ \t]*s\.dependency[ \t]+(['"])#{Regexp.escape(name)}\2[ \t]*,[ \t]*)(['"])>= #{PLATFORM_VERSION}\3/
        replace!(podspec, pattern, "podspec 的 #{name} 依赖") { |match| "#{match[1]}#{match[3]}>= #{ios}#{match[3]}" }
      end
      File.write(podspec_path, podspec)
      SDKRelease.update_version(podspec_path, version)
      @commands.run(RbConfig.ruby, "-c", podspec_path)

      gradle_path = File.join(root, "android/build.gradle")
      gradle = File.read(gradle_path)
      pattern = /^([ \t]*implementation\s*\(?\s*)(['"])com\.hx\.sdk:hx-sdk:#{PLATFORM_VERSION}\2/
      replace!(gradle, pattern, "Gradle 的 com.hx.sdk:hx-sdk 依赖") { |match| "#{match[1]}#{match[2]}com.hx.sdk:hx-sdk:#{android}#{match[2]}" }
      File.write(gradle_path, gradle)

      update_install_examples(root, version, ios)
      changelog = File.join(root, "CHANGELOG.md")
      entry = "## #{version}\n\n* 🍎 iOS HXSDK 最低版本为 #{ios}\n* 🤖 Android HXSDK 版本为 #{android}\n\n"
      File.write(changelog, entry + File.read(changelog))
    end

    def update_install_examples(root, version, ios)
      %w[README.md example/pubspec.yaml].each do |file|
        path = File.join(root, file)
        text = File.read(path)
        pattern = %r{(^[ \t]*(?:\#[ \t]*)?url: https://gitee\.com/hx-sdk-android/flutter_ads_hx\.git[ \t]*\n[ \t]*(?:\#[ \t]*)?ref: )#{PLATFORM_VERSION}(?=[ \t]*(?:\#.*)?$)}
        replace!(text, pattern, "#{file} 的安装 tag") { |match| "#{match[1]}#{version}" }
        if file == "README.md"
          text.gsub!(/(CocoaPods 找不到 HXSDK )#{PLATFORM_VERSION}/) { "#{Regexp.last_match(1)}#{ios}" }
          text.gsub!(/(`HXSDK\/HJT` 版本，请将它也升级到 `)#{PLATFORM_VERSION}/) { "#{Regexp.last_match(1)}#{ios}" }
        end
        File.write(path, text)
      end
    end

    def replace!(content, pattern, label)
      raise Error, "#{label} 必须有且只有一处" unless content.scan(pattern).size == 1

      content.sub!(pattern) { yield Regexp.last_match }
    end

    def published_release
      commits = git("log", "--format=%H", "--extended-regexp", "--grep=^Flutter-Release-Run-ID: #{@run_id}$", capture: true).lines.map(&:strip)
      return if commits.empty?
      raise Error, "同一次 GitHub 运行存在多个发布提交" unless commits.one?

      commit = commits.first
      pubspec = YAML.safe_load(git("show", "#{commit}:pubspec.yaml", capture: true))
      version = pubspec.fetch("version", "")
      raise Error, "上次运行的 Flutter 版本无法识别" unless VERSION.match?(version.to_s)
      tag_commit = git("rev-parse", "--verify", "refs/tags/#{version}^{commit}", capture: true)
      raise Error, "tag #{version} 与上次运行的发布提交不匹配" unless tag_commit == commit

      message = git("show", "-s", "--format=%B", commit, capture: true)
      ios = message[/^iOS-HXSDK-Version: (#{PLATFORM_VERSION})$/, 1]
      android = message[/^Android-HXSDK-Version: (#{PLATFORM_VERSION})$/, 1]
      raise Error, "上次运行的发布提交缺少原生版本记录" unless ios && android

      [version, ios, android]
    end

    def publish(version, ios, android)
      message = "release: #{version}\n\niOS-HXSDK-Version: #{ios}\nAndroid-HXSDK-Version: #{android}\nFlutter-Release-Run-ID: #{@run_id}"
      git("config", "user.name", "github-actions")
      git("config", "user.email", "github-actions@users.noreply.github.com")
      git("add", "--", *RELEASE_FILES)
      git("commit", "-m", message)
      git("tag", "-a", version, "-m", message)
      git("push", "--atomic", "origin", "HEAD:refs/heads/#{BRANCH}", "refs/tags/#{version}")
    end

    def report(status, version, ios, android)
      summary = <<~MARKDOWN
        ### flutter_ads_hx #{status}

        | Flutter tag | iOS HXSDK | Android HXSDK |
        | --- | --- | --- |
        | `#{version}` | `#{ios}` | `#{android}` |
      MARKDOWN
      puts summary
      if (summary_path = @env["GITHUB_STEP_SUMMARY"])
        File.open(summary_path, "a") { |file| file.puts(summary) }
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    FlutterAdsRelease::Runner.new.run
  rescue StandardError => e
    abort "Flutter 插件发布失败：#{e.message}"
  end
end
