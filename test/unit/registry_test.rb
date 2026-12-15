# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Registry.register is how other plugins expose tools. Anything it accepts runs
# through ScopeChallenge, which fails closed on undeclared or cross-tier
# permissions, so the checks here stop a bad registration from breaking every
# OAuth sign-in.
class RedmineMcpPluginRegistryTest < ActiveSupport::TestCase
  def setup
    @saved_tools = RedmineMcpPlugin::Registry.send(:external_tools).dup
    @saved_sources = RedmineMcpPlugin::Registry.send(:sources).dup
  end

  def teardown
    RedmineMcpPlugin::Registry.instance_variable_set(:@external_tools, @saved_tools)
    RedmineMcpPlugin::Registry.instance_variable_set(:@sources, @saved_sources)
  end

  def test_registered_tool_is_appended_after_the_built_in_tools
    tool = tool_class('external_read', permission: :view_issues)
    RedmineMcpPlugin::Registry.register(tool, plugin: :other_plugin)

    assert_equal tool, RedmineMcpPlugin::Registry.all.last
    assert_equal RedmineMcpPlugin::Registry.built_in, RedmineMcpPlugin::Registry.all[0...-1]
    assert_equal 'other_plugin', RedmineMcpPlugin::Registry.source_of(tool)
    assert_nil RedmineMcpPlugin::Registry.source_of(RedmineMcpPlugin::Tools::WhoAmI)
  end

  def test_registering_the_same_name_again_replaces_the_tool
    first = tool_class('external_read')
    second = tool_class('external_read')
    RedmineMcpPlugin::Registry.register(first)
    RedmineMcpPlugin::Registry.register(second)

    assert_equal [second], RedmineMcpPlugin::Registry.external
  end

  def test_refuses_a_class_outside_tools_base
    assert_raises(ArgumentError) { RedmineMcpPlugin::Registry.register(Class.new(MCP::Tool)) }
    assert_raises(ArgumentError) { RedmineMcpPlugin::Registry.register(Object) }
  end

  def test_refuses_a_built_in_tool_name
    assert_raises(ArgumentError) { RedmineMcpPlugin::Registry.register(tool_class('get_issue')) }
    assert_empty RedmineMcpPlugin::Registry.external
  end

  def test_refuses_a_permission_without_a_scope_tier
    assert_raises(ArgumentError) do
      RedmineMcpPlugin::Registry.register(tool_class('external_read', permission: :manage_members))
    end
  end

  def test_refuses_a_permission_in_the_wrong_tier
    assert_raises(ArgumentError) do
      RedmineMcpPlugin::Registry.register(tool_class('external_read', permission: :log_time))
    end
    assert_raises(ArgumentError) do
      RedmineMcpPlugin::Registry.register(tool_class('external_write', permission: :view_issues, write: true))
    end
  end

  def test_registered_write_tool_is_offered_as_a_sign_in_scope_only
    RedmineMcpPlugin::Registry.register(tool_class('external_write', permission: :log_time, write: true))

    assert_includes RedmineMcpPlugin::ScopeChallenge.offered_write_scopes, :log_time
  end

  private

  def tool_class(name, permission: nil, write: false)
    required = permission
    mutating = write
    Class.new(RedmineMcpPlugin::Tools::Base) do
      tool_name name
      description 'Test tool'
      self.permission(required) if required
      self.write(true) if mutating
    end
  end
end
