# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"

class NativeReleaseWorkflowTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def test_native_project_selection
    { "ios" => "NATIVE_PROJECT", "android" => "NATIVE_ANDROID_PROJECT" }.each do |platform, variable|
      workflow = YAML.load_file("#{ROOT}/.github/workflows/release-native-#{platform}.yml")
      input = (workflow["on"] || workflow[true]).fetch("workflow_dispatch").fetch("inputs").fetch("project")
      assert_equal "ftm", input.fetch("default")
      assert_includes input.fetch("options"), "ftm"
      steps = workflow.fetch("jobs").fetch("release").fetch("steps")
      selector = steps.find { |step| step["id"] == "native_project" }
      assert_equal "${{ inputs.project }}", selector.dig("env", "PROJECT_ALIAS")
      repos = steps.filter_map { |step| step.dig("env", "TARGET_REPO") }
      assert_equal ["${{ secrets[steps.native_project.outputs.repo_secret] }}"] * 2, repos

      (input["options"] + ["unknown-project"]).each do |key|
        Dir.mktmpdir do |dir|
          env = { "PROJECT_ALIAS" => key, "GITHUB_ENV" => "#{dir}/env", "GITHUB_OUTPUT" => "#{dir}/out" }
          _, error, status = Open3.capture3(env, "bash", "-ec", selector.fetch("run"), chdir: ROOT)
          if key == "unknown-project"
            refute status.success?
            refute File.exist?(env["GITHUB_OUTPUT"])
            next
          end
          assert status.success?, error
          assert_equal "#{variable}=#{key}\n", File.read(env["GITHUB_ENV"])
          assert_equal "repo_secret=#{key.upcase}_#{platform.upcase}_REPO\n", File.read(env["GITHUB_OUTPUT"])
        end
      end
    end
  end
end
