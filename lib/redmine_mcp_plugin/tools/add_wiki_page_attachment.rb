# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    # Attaches a pending upload to an existing wiki page, under the rules of
    # core's WikiController#add_attachment: edit_wiki_pages, and
    # protect_wiki_pages as well once the page is protected.
    class AddWikiPageAttachment < Base
      tool_name 'add_wiki_page_attachment'
      title 'Add attachment to wiki page'
      description 'Attach an uploaded file to an existing wiki page. Upload the file first with ' \
                  'request_attachment_upload, then pass the upload_token from the upload response.'
      permission :edit_wiki_pages
      write true
      destructive false
      input_schema(
        'type' => 'object',
        'properties' => {
          'project' => { 'type' => %w[string integer],
                         'description' => 'Project identifier or numeric id.' },
          'title' => { 'type' => 'string', 'description' => 'Wiki page title.' },
          'upload_token' => { 'type' => 'string',
                              'description' => 'The upload_token returned when the file was uploaded.' },
          'description' => { 'type' => 'string',
                             'description' => 'Optional description shown next to the file (maximum 255 characters).' }
        },
        'required' => %w[project title upload_token],
        'additionalProperties' => false
      )

      private

      def perform(arguments)
        project = fetch_project(arguments['project'])
        wiki = fetch_wiki(project)
        authorize!(:edit_wiki_pages, project)

        page = wiki.find_page(arguments['title'].to_s)
        raise ToolError, "No wiki page titled #{arguments['title'].inspect} in #{project.identifier}" if page.nil?
        # user carries the token's OAuth scopes, so this is scope-narrowed too.
        raise ToolError, 'You do not have permission to do that' unless page.editable_by?(user)

        attachment = Uploads.pending!(user, arguments['upload_token'])
        result = page.save_attachments(
          [{ 'token' => attachment.token, 'description' => arguments['description'].to_s }], user
        )
        errors = result[:unsaved].flat_map { |unsaved| unsaved.errors.full_messages }
        raise ToolError, "Could not add attachment: #{errors.join('; ')}" if errors.any?

        page.attach_saved_attachments
        { title: page.title, project_identifier: project.identifier,
          attachment: attachment_metadata(attachment.reload) }
      end
    end
  end
end
