# frozen_string_literal: true

module Api
  module V1
    # The website's Credit Application tile (Tom, 2026-12-07). Adding the tile
    # finds or makes the dealer's own "Apply for Financing" form: name, email
    # and mobile, then the standard Credit Application opens in place.
    class CreditApplicationFormsController < ApplicationController
      include FeatureGating
      before_action :set_company_scope
      # Only for dealers with Credit Applications turned on (Tom, 2026-12-08).
      require_module! 'finance.applications'

      FORM_NAME = 'Apply for Financing'

      # POST /api/v1/credit_application_forms/website
      def website
        return unless authorize_action!('websites', 'update')

        template = CreditApplications::StandardTemplate.current
        return render(json: { error: 'The standard Credit Application is not set up yet.' }, status: :unprocessable_entity) unless template

        form = @company.intake_forms.where(credit_application_template_id: template.id, is_active: true).order(:id).first
        form ||= @company.intake_forms.create!(
          name: FORM_NAME,
          description: 'Opened by the Credit Application tile on your website.',
          schema: SCHEMA, is_active: true, auto_create_lead: true, auto_create_activity: true,
          submit_button_text: 'Start my application', thank_you_message: 'Thank you',
          credit_application_template_id: template.id, notified_user_id: notice_person&.id
        )
        render json: { id: form.id, publicId: form.public_id, name: form.name }
      end

      SCHEMA = [
        { 'id' => 'ca_first', 'name' => 'first_name', 'label' => 'First name', 'type' => 'text', 'required' => true, 'order' => 1, 'isActive' => true, 'leadField' => 'first_name', 'width' => 'half' },
        { 'id' => 'ca_last', 'name' => 'last_name', 'label' => 'Last name', 'type' => 'text', 'required' => true, 'order' => 2, 'isActive' => true, 'leadField' => 'last_name', 'width' => 'half' },
        { 'id' => 'ca_email', 'name' => 'email', 'label' => 'Email', 'type' => 'email', 'required' => true, 'order' => 3, 'isActive' => true, 'leadField' => 'email' },
        { 'id' => 'ca_phone', 'name' => 'phone', 'label' => 'Mobile phone', 'type' => 'tel', 'required' => true, 'order' => 4, 'isActive' => true, 'leadField' => 'phone',
          'helpText' => 'We text a code to this number to keep your application private.' }
      ].freeze

      private

      # Who hears about new applications: the person adding the tile when they
      # work at this dealership, else its first company admin. A platform admin
      # adding it while viewing a dealer is not one of the dealer's people
      # (staging 2026-12-08: Tom as platform admin in Summit Park got a 422).
      def notice_person
        return current_user if current_user.company_id == @company.id

        @company.users.where(role: 'company_admin', deleted_at: nil).order(:id).first
      end
    end
  end
end
