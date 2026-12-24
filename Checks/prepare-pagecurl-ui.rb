require 'xcodeproj'
project = Xcodeproj::Project.open('MangaReader.xcodeproj')
app = project.targets.find { |t| t.name == 'MangaReader' }
test = project.new_target(:ui_test_bundle, 'MangaReaderUITests', :ios, '17.0')
test.add_dependency(app)
test.add_file_references([project.main_group.new_file('Checks/PageCurlUITests.swift')])
test.build_configurations.each do |config|
  config.build_settings['SWIFT_VERSION'] = '5.0'
  config.build_settings['PRODUCT_NAME'] = '$(TARGET_NAME)'
  config.build_settings['GENERATE_INFOPLIST_FILE'] = 'YES'
  config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'io.mangareader.library.uitests'
  config.build_settings['TEST_TARGET_NAME'] = 'MangaReader'
  config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
  config.build_settings['TARGETED_DEVICE_FAMILY'] = '1,2'
end
project.save
scheme = Xcodeproj::XCScheme.new
scheme.add_build_target(app)
scheme.add_test_target(test)
scheme.test_action.build_configuration = 'Debug'
scheme.save_as('MangaReader.xcodeproj', 'PageCurlCheck', true)
