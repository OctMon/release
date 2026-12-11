# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../fastlane/lib/ios_signing_preflight"

class IOSSigningPreflightTest < Minitest::Test
  APP = "com.limeng.music.therapy"
  WIDGET = "#{APP}.ListeningWidget"

  def test_existing_profiles_do_not_trigger_creation
    Dir.mktmpdir do |dir|
      FileUtils.touch(File.join(dir, "AppStore_#{APP}.mobileprovision"))
      FileUtils.touch(File.join(dir, "AppStore_#{WIDGET}.mobileprovision"))
      missing = IOSSigningPreflight.missing_profiles(dir, [APP, WIDGET])
      calls = []
      IOSSigningPreflight.ensure_missing!(missing, app_id_exists: ->(_) { true },
                                          create_app_id: ->(id) { calls << id }, sync: ->(ids) { calls << ids })
      assert_empty calls
    end
  end

  def test_only_missing_widget_is_created_and_synced_once
    Dir.mktmpdir do |dir|
      FileUtils.touch(File.join(dir, "AppStore_#{APP}.mobileprovision"))
      missing = IOSSigningPreflight.missing_profiles(dir, [APP, WIDGET])
      calls = []
      IOSSigningPreflight.ensure_missing!(missing, app_id_exists: ->(_) { false },
                                          create_app_id: ->(id) { calls << [:create, id] },
                                          sync: ->(ids) { calls << [:match, ids] })
      assert_equal [[:create, WIDGET], [:match, [WIDGET]]], calls
    end
  end

  def test_missing_target_mapping_fails_before_signing
    Dir.mktmpdir do |dir|
      project = Xcodeproj::Project.new(File.join(dir, "ios", "Runner.xcodeproj"))
      project.new_target(:application, "Runner", :ios, "15.0")
      project.new_target(:app_extension, "ListeningWidget", :ios, "15.0")
      project.targets.each do |target|
        target.build_configurations.each do |configuration|
          configuration.build_settings["PRODUCT_BUNDLE_IDENTIFIER"] = target.name == "Runner" ? APP : WIDGET
        end
      end
      project.save
      error = assert_raises(IOSSigningPreflight::Error) do
        IOSSigningPreflight.targets!(dir, "bundle_identifiers" => [{ "identifier" => APP, "targets" => ["Runner"] }])
      end
      assert_includes error.message, "ListeningWidget"
    end
  end

  def test_match_write_failure_stops_without_retry
    attempts = 0
    error = assert_raises(IOSSigningPreflight::Error) do
      IOSSigningPreflight.ensure_missing!([WIDGET], app_id_exists: ->(_) { true },
                                          create_app_id: ->(_) { flunk "App ID exists" },
                                          sync: lambda do |_|
                                            attempts += 1
                                            raise "permission denied"
                                          end)
    end
    assert_equal 1, attempts
    assert_includes error.message, "Match 仓库写权限"
  end
end
