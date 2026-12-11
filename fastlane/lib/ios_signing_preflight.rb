# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require "xcodeproj"

module IOSSigningPreflight
  class Error < StandardError; end

  module_function

  def targets!(project_root, ios)
    project = Xcodeproj::Project.open(File.join(project_root, "ios", "Runner.xcodeproj"))
    configured = ios.fetch("bundle_identifiers").flat_map do |item|
      item.fetch("targets").map { |name| [name, item.fetch("identifier")] }
    end.to_h
    app = project.targets.find { |target| target.name == "Runner" }
    raise Error, "iOS 工程缺少 Runner target" unless app

    expected = [app, *project.targets.select(&:extension_target_type?)].uniq
    missing = expected.map(&:name) - configured.keys
    unless missing.empty?
      raise Error, "主工程 .github/release.yml 的 ios.bundle_identifiers 缺少 target: #{missing.join(', ')}"
    end
    expected.each do |target|
      identifiers = target.build_configurations.map { |item| item.build_settings["PRODUCT_BUNDLE_IDENTIFIER"] }.uniq
      unless identifiers == [configured.fetch(target.name)]
        raise Error, "#{target.name} 的 Bundle ID 与 .github/release.yml 不一致：#{identifiers.join(', ')}"
      end
    end
    configured.values_at(*expected.map(&:name)).uniq
  end

  def missing_profiles(profile_dir, identifiers)
    identifiers.reject do |identifier|
      %w[mobileprovision provisionprofile].any? do |extension|
        File.file?(File.join(profile_dir, "AppStore_#{identifier}.#{extension}"))
      end
    end
  end

  def with_missing_profiles(git_url, identifiers)
    Dir.mktmpdir("ios-match-preflight-") do |dir|
      checkout = File.join(dir, "match")
      _, error, status = Open3.capture3("git", "clone", "--quiet", "--depth=1", git_url, checkout)
      raise Error, "签名预检无法读取 Match 仓库：#{error.strip}" unless status.success?

      yield missing_profiles(File.join(checkout, "profiles", "appstore"), identifiers)
    end
  end

  def ensure_missing!(identifiers, app_id_exists:, create_app_id:, sync:)
    identifiers.each do |identifier|
      create_app_id.call(identifier) unless app_id_exists.call(identifier)
    end
    sync.call(identifiers) unless identifiers.empty?
  rescue StandardError => error
    raise Error, "#{identifiers.join(', ')} 的签名创建或回推失败；请检查 Apple API 权限及 Match 仓库写权限：#{error.message}", cause: error
  end
end
