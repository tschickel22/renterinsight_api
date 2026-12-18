# frozen_string_literal: true

module Api
  module Auth
    class MagicLinkController < ApplicationController
      skip_before_action :authenticate, only: [:request_magic_link, :verify_magic_link]
      include AbuseRateLimit
      abuse_limit to: 10, within: 15.minutes, only: :request_magic_link, name: 'magic-ip'
      abuse_limit to: 5, within: 1.hour, only: :request_magic_link, name: 'magic-email', by: AbuseRateLimit::BY_EMAIL
      abuse_limit to: 20, within: 15.minutes, only: :verify_magic_link, name: 'magic-verify'

      # Same wording whether or not the address matched, for the same reason as
      # PasswordResetService::NEUTRAL_SENT_MESSAGE, and phrased so it never claims a delivery
      # that did not happen.
      NEUTRAL_SENT_MESSAGE = 'If an account exists for that address, a sign-in link is on ' \
                             'the way. If nothing arrives within a few minutes, confirm the ' \
                             'address is the one your account uses, then contact your ' \
                             'administrator.'

      # POST /api/auth/request_magic_link
      def request_magic_link
        email = params[:email]&.downcase&.strip

        if email.blank?
          render json: {
            success: false,
            error: 'Email is required'
          }, status: :bad_request
          return
        end

        # Try to find user in either table
        user = find_user_by_email(email)

        # Send only when there is somebody to send to, but answer identically either way.
        # These branches used to return different wording, which defeated the point of the
        # second one: comparing responses revealed which addresses hold accounts. The shared
        # message also stops the found case claiming delivery outright, which left a user
        # whose account address had changed waiting on mail nobody had sent.
        generate_and_send_magic_link(user) if user

        render json: {
          success: true,
          message: NEUTRAL_SENT_MESSAGE
        }, status: :ok
      rescue StandardError => e
        Rails.logger.error("Magic link request error: #{e.message}")
        Rails.logger.error(e.backtrace.join("\n"))
        render json: {
          success: false,
          error: 'An error occurred. Please try again later.'
        }, status: :internal_server_error
      end

      # GET /api/auth/verify_magic_link
      def verify_magic_link
        token = params[:token]

        if token.blank?
          render json: {
            success: false,
            error: 'Token is required'
          }, status: :bad_request
          return
        end

        # Try to find token in either table
        user = find_user_by_token(token)

        if user && token_valid?(user)
          # Clear the token
          clear_magic_link_token(user)
          
          # Generate JWT
          jwt_token = generate_jwt(user)
          
          # Build user payload
          user_data = user_payload(user)
          
          Rails.logger.info "[MagicLinkController] Verification successful for #{user[:type]}: #{user_data[:email]}"
          Rails.logger.info "[MagicLinkController] Returning user data: #{user_data.keys.join(', ')}"
          
          render json: {
            success: true,
            token: jwt_token,
            user: user_data
          }, status: :ok
        else
          render json: {
            success: false,
            error: 'Invalid or expired magic link'
          }, status: :unauthorized
        end
      rescue StandardError => e
        Rails.logger.error("Magic link verification error: #{e.message}")
        Rails.logger.error(e.backtrace.join("\n"))
        render json: {
          success: false,
          error: 'Failed to verify magic link. Please try again.'
        }, status: :internal_server_error
      end

      private

      def find_user_by_email(email)
        # Try admin/staff users first
        user = User.sign_in_accounts.find_by(email: email)
        return { type: 'User', record: user } if user

        # Try client portal users
        buyer_access = BuyerPortalAccess.find_by(email: email)
        return { type: 'BuyerPortalAccess', record: buyer_access } if buyer_access

        # Vendors sign in from the same page (Carl Parker, Best Buy Homes, 2026-12-18)
        vendor = Vendor.portal_account_for(email)
        return { type: 'Vendor', record: vendor } if vendor

        nil
      end

      def find_user_by_token(token)
        # Try admin/staff users first
        user = User.find_by(magic_link_token: token)
        return { type: 'User', record: user } if user

        # Try client portal users
        buyer_access = BuyerPortalAccess.find_by(login_token: token)
        return { type: 'BuyerPortalAccess', record: buyer_access } if buyer_access

        nil
      end

      def generate_and_send_magic_link(user_data)
        user_type = user_data[:type]
        record = user_data[:record]

        if user_type == 'User'
          # Admin/Staff user
          token = SecureRandom.urlsafe_base64(32)
          record.update!(
            magic_link_token: token,
            magic_link_expires_at: 15.minutes.from_now
          )
          
          MagicLinkMailer.admin_magic_link(record, token).deliver_now
          Rails.logger.info("[MagicLinkController] Magic link sent to admin: #{record.email}")
        elsif user_type == 'Vendor'
          # Verified on the contractor sign-in page, not by verify_magic_link here
          record.send_portal_sign_in_email!
          Rails.logger.info("[MagicLinkController] Sign-in code sent to vendor #{record.id}")
        else
          # Client portal user
          record.generate_login_token
          BuyerPortalService.send_magic_link_email(record)
          Rails.logger.info("[MagicLinkController] Magic link sent to client: #{record.email}")
        end
      end

      def token_valid?(user_data)
        record = user_data[:record]
        user_type = user_data[:type]

        if user_type == 'User'
          # Admin user token validation
          record.magic_link_expires_at && record.magic_link_expires_at > Time.current
        else
          # Client portal user token validation
          record.login_token_valid?
        end
      end

      def clear_magic_link_token(user_data)
        record = user_data[:record]
        user_type = user_data[:type]

        if user_type == 'User'
          record.update!(magic_link_token: nil, magic_link_expires_at: nil, last_sign_in_at: Time.current)
          # Track login activity so staff magic-link logins appear in Company > Users
          # "Last Login" (mirrors login_controller / mfa_controller). Without this,
          # a real magic-link login was recorded nowhere and the user showed "never".
          LoginActivity.record_login(
            user_id: record.id,
            user_type: 'User',
            ip_address: request.remote_ip,
            user_agent: request.user_agent
          )
        else
          # Record login for portal users
          record.record_login!(request.remote_ip) if record.respond_to?(:record_login!)
          record.update!(login_token: nil, login_token_expires_at: nil)
        end
      end

      def generate_jwt(user_data)
        record = user_data[:record]
        user_type = user_data[:type]

        if user_type == 'User'
          # Admin/Staff JWT
          JsonWebToken.encode(user_id: record.id)
        else
          # Client portal JWT
          JsonWebToken.encode(buyer_portal_access_id: record.id)
        end
      end

      def user_payload(user_data)
        record = user_data[:record]
        user_type = user_data[:type]

        if user_type == 'User'
          # Admin/Staff user payload
          {
            id: record.id,
            email: record.email,
            firstName: record.first_name,
            lastName: record.last_name,
            role: record.role,
            companyId: record.company_id,
            user_type: 'admin'
          }
        else
          # Client portal user payload - MUST match PortalAuthContext expectations
          {
            id: record.id,
            account_id: record.buyer_id || 1,
            first_name: record.buyer&.first_name,
            last_name: record.buyer&.last_name,
            email: record.email,
            phone: record.buyer&.phone,
            status: record.portal_enabled ? 'active' : 'inactive',
            created_at: record.created_at&.iso8601,
            updated_at: record.updated_at&.iso8601,
            buyer_type: record.buyer_type,
            buyer_id: record.buyer_id,
            last_login_at: record.last_login_at&.iso8601,
            email_opt_in: record.email_opt_in,
            sms_opt_in: record.sms_opt_in,
            marketing_opt_in: record.marketing_opt_in,
            user_type: 'client',
            role: 'client'
          }
        end
      end
    end
  end
end
