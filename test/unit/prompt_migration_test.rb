# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# The prompt migration must keep its seed data independent of runtime prompt
# classes so a later model or default change cannot alter a fresh install.
class RedmineMcpPluginPromptMigrationTest < ActiveSupport::TestCase
  MIGRATION_PATH = File.expand_path(
    '../../db/migrate/20261127120000_create_redmine_mcp_prompts.rb', __dir__
  )

  def test_migration_does_not_depend_on_runtime_prompt_classes
    source = File.read(MIGRATION_PATH)

    assert_no_match(/RedmineMcpPlugin::/, source)
    assert_match(/Class\.new\(ActiveRecord::Base\)/, source)
    assert_match(/self\.table_name = 'redmine_mcp_prompts'/, source)
    assert_match(/generate_changelog/, source)
    assert_match(/qa_ticket_history_report/, source)
  end
end
