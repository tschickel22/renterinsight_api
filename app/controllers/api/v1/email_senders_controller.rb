class Api::V1::EmailSendersController < ApplicationController
  before_action :set_company_scope

  def index
    return unless authorize_action!('campaigns', 'read')

    render json: {
      user_senders: user_senders + domain_user_senders,
      location_senders: location_senders + domain_location_senders,
      company_senders: company_senders + domain_company_senders,
      sms_senders: sms_senders
    }
  end

  # PUT /api/v1/email_senders/signature
  #
  # The sign-off for campaigns sent as the dealership (scope Company) or as one of
  # its locations (scope Location, with location_id). Blank text clears it, and a
  # location without its own then uses the company's.
  def signature
    return unless authorize_action!('campaigns', 'update')

    case params[:scope].to_s
    when 'Company'
      text = Campaigns::SenderSignature.write('Company', @company.id, params[:text])
    when 'Location'
      location = @company.locations.find_by(id: params[:location_id])
      return render(json: { error: 'Location not found' }, status: :not_found) unless location

      text = Campaigns::SenderSignature.write('Location', location.id, params[:text])
    else
      return render(json: { error: 'scope must be Company or Location' }, status: :unprocessable_entity)
    end

    render json: { scope: params[:scope], location_id: params[:location_id], signature: text }
  end

  private

  def user_senders
    return [] unless defined?(UserEmailConnection)

    # Strictly scope to connections that belong to the current company.
    # Campaign#resolve_email_connection rejects any connection whose
    # company_id does not match the campaign's, so showing a connection
    # the resolver would refuse is a UX trap (picker succeeds, send
    # silently fails).
    #
    # The exception mirrors Campaign#identity_user_mailbox: a platform admin
    # working in a tenant may send as themselves through their own mailbox,
    # so their own connections are offered when they have none here. Only
    # their own; other admins' mailboxes are never listed.
    connections = UserEmailConnection
                    .where(company_id: @company.id, is_active: true)
                    .includes(:user).to_a
    if platform_admin_sender? && connections.none? { |conn| conn.user_id == current_user.id }
      connections += UserEmailConnection.where(user_id: current_user.id, is_active: true)
                                        .includes(:user).order(:id).limit(1).to_a
    end

    connections.map do |conn|
      first_name = conn.user&.first_name
      last_name  = conn.user&.last_name
      user_name  = [first_name, last_name].compact.map(&:to_s).map(&:strip).reject(&:empty?).join(' ').presence

      # Treat the connection's display_name as a customization only when it
      # differs from the email_address. The OAuth flow historically stamped
      # display_name = email, which made the picker show emails instead of
      # names; ignore that case so user_name wins.
      custom_display = conn.display_name.presence
      custom_display = nil if custom_display && custom_display.casecmp(conn.email_address.to_s).zero?

      {
        from_identity_type: 'User',
        from_identity_id: conn.user_id,
        email_address: conn.email_address,
        first_name: first_name,
        last_name: last_name,
        user_name: user_name,
        display_name: user_name || custom_display || conn.email_address,
        provider: conn.provider,
        is_default: conn.user_id == current_user.id,
        is_current_user: conn.user_id == current_user.id,
        connection_id: conn.id,
        status: connection_status(conn)
      }
    end
  end

  def location_senders
    return [] unless defined?(LocationEmailConnection)

    connections = LocationEmailConnection
                    .joins(:location)
                    .where(locations: { company_id: @company.id })
                    .where(is_active: true)

    if current_user.uses_rbac? && !current_user.effective_admin?
      accessible = permission_service.accessible_location_ids
      connections = connections.where(location_id: accessible) if accessible.any?
    end

    connections.map do |conn|
      {
        from_identity_type: 'Location',
        from_identity_id: conn.location_id,
        email_address: conn.email_address,
        display_name: conn.display_name.presence || conn.location&.name,
        provider: conn.provider,
        is_default: false,
        connection_id: conn.id,
        status: connection_status(conn),
        signature: Campaigns::SenderSignature.read('Location', conn.location_id),
        company_signature: Campaigns::SenderSignature.read('Company', @company.id)
      }
    end
  end

  def company_senders
    return [] unless defined?(CompanyEmailConnection)

    connections = CompanyEmailConnection
                    .where(company_id: @company.id, is_active: true)

    connections.map do |conn|
      {
        from_identity_type: 'Company',
        from_identity_id: @company.id,
        email_address: conn.email_address,
        display_name: conn.display_name.presence || @company.name,
        provider: conn.provider,
        is_default: false,
        connection_id: conn.id,
        status: connection_status(conn),
        signature: Campaigns::SenderSignature.read('Company', @company.id)
      }
    end
  end

  # Senders that need no mailbox at all.
  #
  # When the company has verified a sending domain, Campaign#resolve_ses_sending_identity
  # sends as any address on it through SES, mailbox or not. The picker only ever listed
  # connected mailboxes, so a dealer who verified their domain still could not choose
  # the dealership itself, a location, or a teammate who never connected one (Easy
  # Homesource, 2026-12-03). These entries carry connection_id nil and
  # sends_via 'verified_domain'. Anyone already listed through a mailbox is skipped.

  def verified_email_domains
    @verified_email_domains ||= CompanyDomain.email_verified.where(company_id: @company.id).map(&:email_domain)
  end

  def on_verified_domain?(address)
    host = address.to_s.split('@').last.to_s.downcase.strip
    return false if host.blank? || !address.to_s.include?('@')

    verified_email_domains.any? { |d| host == d || host.end_with?(".#{d}") }
  end

  def domain_sender(fields)
    fields.merge(provider: 'aws_ses', is_default: false, connection_id: nil,
                 status: 'healthy', sends_via: 'verified_domain')
  end

  def domain_user_senders
    return [] if verified_email_domains.empty?

    with_mailbox = UserEmailConnection.where(company_id: @company.id, is_active: true).pluck(:user_id)
    @company.users.where(deleted_at: nil, status: 'active').where.not(id: with_mailbox).order(:first_name, :last_name).filter_map do |user|
      next unless on_verified_domain?(user.email)

      user_name = [user.first_name, user.last_name].map(&:to_s).map(&:strip).reject(&:empty?).join(' ').presence
      domain_sender(
        from_identity_type: 'User', from_identity_id: user.id, email_address: user.email,
        first_name: user.first_name, last_name: user.last_name, user_name: user_name,
        display_name: user_name || user.email,
        is_current_user: user.id == current_user.id
      )
    end
  end

  def domain_location_senders
    return [] if verified_email_domains.empty?

    with_mailbox = LocationEmailConnection.where(company_id: @company.id, is_active: true).pluck(:location_id)
    locations = @company.locations.where.not(id: with_mailbox)
    if current_user.uses_rbac? && !current_user.effective_admin?
      accessible = permission_service.accessible_location_ids
      locations = locations.where(id: accessible) if accessible.any?
    end
    company_signature = Campaigns::SenderSignature.read('Company', @company.id)

    locations.order(:name).filter_map do |location|
      next unless on_verified_domain?(location.email)

      domain_sender(
        from_identity_type: 'Location', from_identity_id: location.id, email_address: location.email,
        display_name: location.name,
        signature: Campaigns::SenderSignature.read('Location', location.id),
        company_signature: company_signature
      )
    end
  end

  def domain_company_senders
    return [] if verified_email_domains.empty?
    return [] if CompanyEmailConnection.where(company_id: @company.id, is_active: true).exists?
    return [] unless on_verified_domain?(@company.email)

    [domain_sender(
      from_identity_type: 'Company', from_identity_id: @company.id, email_address: @company.email,
      display_name: @company.name,
      signature: Campaigns::SenderSignature.read('Company', @company.id)
    )]
  end

  def platform_admin_sender?
    current_user.platform_admin? || current_user.super_admin?
  end

  def connection_status(conn)
    return 'needs_reconnect' if conn.oauth_token_encrypted.blank?
    # A revoked grant keeps its token columns, so expiry alone called it healthy.
    return 'needs_reconnect' if conn.respond_to?(:needs_reauth?) && conn.needs_reauth?

    expiry = conn.oauth_expires_at
    return 'healthy' if expiry.nil? || expiry > Time.current

    conn.oauth_refresh_token_encrypted.present? ? 'healthy' : 'needs_reconnect'
  end

  def sms_senders
    return [] unless defined?(TwilioAccount)

    accounts = @company.twilio_accounts.sending

    accounts.map do |acct|
      {
        from_identity_type: 'Company',
        from_identity_id: @company.id,
        phone_number: acct.phone_number,
        display_name: @company.name,
        is_default: false
      }
    end
  end
end
