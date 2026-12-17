# frozen_string_literal: true

# Receives the file for a single-use upload URL issued by the
# request_attachment_upload tool and stores it as a pending attachment. See
# RedmineMcpPlugin::Uploads for why the URL token is the only credential.
class McpUploadsController < ApplicationController
  UNKNOWN_URL = 'This upload URL is unknown, expired or already used. ' \
                'Get a new one with request_attachment_upload.'

  # The token in the path authenticates the request; there is no session to
  # forge, and no login to require when Redmine demands authentication.
  skip_before_action :verify_authenticity_token
  skip_before_action :check_if_login_required, raise: false

  before_action :require_writable_endpoint

  def create
    user = RedmineMcpPlugin::Uploads.claim(params[:token])
    return refuse(:not_found, UNKNOWN_URL) if user.nil?

    file = params[RedmineMcpPlugin::Uploads::FORM_FIELD]
    unless file.respond_to?(:original_filename)
      return refuse(:unprocessable_entity,
                    "Send the file as the multipart form field \"#{RedmineMcpPlugin::Uploads::FORM_FIELD}\". " \
                    'This URL is now used up; get a new one with request_attachment_upload.')
    end

    attachment = Attachment.new(file: file)
    attachment.author = user
    unless attachment.save
      return refuse(:unprocessable_entity,
                    "#{attachment.errors.full_messages.join('; ')}. " \
                    'This URL is now used up; get a new one with request_attachment_upload.')
    end

    render json: {
      upload_token: attachment.token,
      filename: attachment.filename,
      filesize: attachment.filesize,
      content_type: attachment.content_type.presence
    }, status: :created
  end

  private

  # Uploading is a write: it follows the endpoint switch and read-only mode,
  # also for a URL issued before either changed.
  def require_writable_endpoint
    settings = RedmineMcpPlugin::Settings
    return if settings.enabled? && !settings.read_only?

    refuse(:forbidden, 'Uploads are not available')
  end

  def refuse(status, message)
    render json: { error: message }, status: status
  end
end
