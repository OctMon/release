# frozen_string_literal: true

require "minitest/autorun"
require "yaml"
require "tmpdir"
require "fileutils"
require "open3"
require_relative "../fastlane/lib/release_config"

class FlutterReleaseWorkflowTest < Minitest::Test
  def setup
    @workflow = YAML.load_file(File.expand_path("../.github/workflows/release.yml", __dir__))
    @job = @workflow.fetch("jobs").fetch("build")
    @steps = @job.fetch("steps")
  end

  def step(name)
    @steps.find { |item| item["name"] == name } || raise("Missing step: #{name}")
  end

  def test_every_project_choice_resolves_its_own_repository
    trigger = @workflow.fetch("on") { @workflow.fetch(true) }
    choices = trigger.fetch("workflow_dispatch").fetch("inputs").fetch("environment").fetch("options")
    assert_includes choices, "YYL"
    Dir.mktmpdir do |dir|
      choices.reject { |choice| choice == "请选择" }.each do |choice|
        key = "#{choice}_REPO"
        assert_equal "${{ secrets.#{choice} }}", @job.fetch("env").fetch(key)
        output = File.join(dir, "env")
        File.write(output, "")
        env = { "SELECTED_ENVIRONMENT" => choice, key => "ssh://example/#{choice}.git", "GITHUB_ENV" => output }
        _, error, status = Open3.capture3(env, "bash", "-eu", "-c", step("Select target repository").fetch("run"))
        assert status.success?, error
        assert_equal "REPO=ssh://example/#{choice}.git\n", File.read(output)
      end
    end
  end

  def test_empty_yyl_secret_fails_before_checkout
    _, _, status = Open3.capture3(
      { "SELECTED_ENVIRONMENT" => "YYL", "YYL_REPO" => "" },
      "bash", "-eu", "-c", step("Select target repository").fetch("run")
    )
    refute status.success?
  end

  def test_icons_for_production_beta_and_missing_beta
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "icons"))
      File.write(File.join(dir, "icons/icon.png"), "production")
      # Capture yq's update expression without requiring yq or changing a pubspec.
      yq = File.join(dir, "yq")
      File.write(yq, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$YQ_CAPTURE\"\n")
      FileUtils.chmod(0755, yq)
      [["production", false, "icon.png"], ["beta", false, "icon.png"],
       ["beta", true, "icon_beta.png"], ["production", true, "icon.png"]].each do |flavor, beta, expected|
        beta_icon = File.join(dir, "icons/icon_beta.png")
        beta ? File.write(beta_icon, "beta") : FileUtils.rm_f(beta_icon)
        capture = File.join(dir, "capture")
        env = { "BUILD_FLAVOR" => flavor, "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "YQ_CAPTURE" => capture }
        _, error, status = Open3.capture3(env, "bash", "-eu", "-c", step("Set launcher icon").fetch("run"), chdir: dir)
        assert status.success?, error
        expression = File.read(capture)
        assert_includes expression, ".flutter_launcher_icons.image_path = \"icons/#{expected}\""
        assert_includes expression, ".flutter_launcher_icons.adaptive_icon_foreground = \"icons/#{expected}\""
      end
    end
  end

  def test_dependencies_are_installed_before_generating_icons
    install = step("Install Flutter dependencies")
    assert_equal "flutter pub get", install.fetch("run")
    assert_equal "${{ env.TARGET_APP_DIR }}", install.fetch("working-directory")
    assert_operator @steps.index(install), :<, @steps.index(step("Generate launcher icons"))
  end
end
