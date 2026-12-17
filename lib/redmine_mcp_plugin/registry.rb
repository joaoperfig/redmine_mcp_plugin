# frozen_string_literal: true

module RedmineMcpPlugin
  # Explicitly registers exposed tools so a stray file cannot become an
  # authenticated endpoint without a visible registry change. Other plugins
  # add tools only by naming their classes in `register`, from their init.rb.
  module Registry
    class << self
      def all
        built_in + external
      end

      def built_in
        [
          Tools::WhoAmI,
          Tools::ListProjects,
          Tools::GetProject,
          Tools::GetIssue,
          Tools::GetAttachment,
          Tools::SearchIssues,
          Tools::ListWikiPages,
          Tools::GetWikiPage,
          Tools::ListEnumerations,
          Tools::ListTimeEntryActivities,
          Tools::ListTimeEntryFields,
          Tools::ListTimeEntries,
          Tools::ListStatuses,
          Tools::ListVersions,
          Tools::ListUsers,
          Tools::GetGroup,
          Tools::ListIssueCustomFields,
          Tools::CreateIssue,
          Tools::UpdateIssue,
          Tools::AddIssueNote,
          Tools::LogTime,
          Tools::CreateVersion,
          Tools::CreateWikiPage,
          Tools::RequestAttachmentUpload,
          Tools::AddIssueAttachment,
          Tools::AddWikiPageAttachment
        ]
      end

      # Tools registered by other plugins, in registration order.
      def external
        external_tools.dup
      end

      # Exposes another plugin's tool classes on this endpoint. Call it from
      # that plugin's init.rb, guarded by
      # `Redmine::Plugin.installed?(:redmine_mcp_plugin)`. +plugin+ names the
      # registering plugin for the settings page.
      #
      # Re-registering a tool_name replaces the earlier class, so code reloading
      # in development does not duplicate it. Everything else that could break
      # the endpoint for all users is refused here, at boot, instead of at
      # request time: initial_scopes and challenge headers fail closed on a
      # permission ScopeChallenge does not declare, or one in the wrong tier,
      # which would turn every OAuth 401 and sign-in into a server error.
      def register(*tools, plugin: nil)
        tools.flatten.each do |tool|
          validate_external!(tool)
          external_tools.reject! { |existing| existing.tool_name == tool.tool_name }
          external_tools << tool
          sources[tool.tool_name] = plugin&.to_s
        end
      end

      # The plugin that registered +tool+, or nil for a built-in tool or one
      # registered without naming its plugin.
      def source_of(tool)
        sources[tool.tool_name] if external_tools.include?(tool)
      end

      private

      def external_tools
        @external_tools ||= []
      end

      def sources
        @sources ||= {}
      end

      def validate_external!(tool)
        unless tool.is_a?(Class) && tool < Tools::Base
          raise ArgumentError, "#{tool.inspect} must inherit from RedmineMcpPlugin::Tools::Base"
        end

        name = tool.tool_name.to_s
        raise ArgumentError, "#{tool} has no tool_name" if name.empty?
        if built_in.any? { |built| built.tool_name == name }
          raise ArgumentError, "#{tool} cannot replace the built-in tool #{name}"
        end

        permission = tool.mcp_permission
        return if permission.nil?

        tier = ScopeChallenge::SCOPE_TIERS[permission.to_sym]
        raise ArgumentError, "#{tool} declares permission #{permission}, which has no OAuth scope tier" if tier.nil?

        expected = tool.write? ? :write : :read
        return if tier == expected

        raise ArgumentError, "#{tool} is a #{expected} tool but declares the #{tier} permission #{permission}"
      end
    end
  end
end
