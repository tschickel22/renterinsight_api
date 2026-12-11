# frozen_string_literal: true

# The morning onboarding summary (Onboarding::DailySummary, backlog E97).
# System-facing, so it uses the platform brand.
class OnboardingMailer < ApplicationMailer
  # sections: [{ name:, company_id:, lines: [String], client: Boolean }]
  def daily(user, sections)
    @user = user
    @sections = sections
    @brand = Brand.current
    base = @brand.app_url.to_s.chomp('/')
    @client = sections.all? { |s| s[:client] }
    @url = @client ? "#{base}/?getting_started=1" : "#{base}/admin/onboarding"
    count = sections.sum { |s| s[:lines].size }
    subject = @client ? "Your #{@brand.name} setup: #{count} #{'update'.pluralize(count)}" : "Client onboarding: #{count} #{'update'.pluralize(count)} across #{sections.size} #{'client'.pluralize(sections.size)}"
    mail(to: user.email, from: default_from_address, subject: subject)
  end

  # An item assigned to someone, sent when we tick "Email them now". Replies
  # go to whoever sent it.
  def assigned(user, item, sender)
    @user = user
    @item = item
    @sender = sender
    @brand = Brand.current
    @client = user.company_id == item.company_id
    @url = Onboarding::Checklist.item_link(item, user)
    @button_img = getting_started_button_url
    mail(to: user.email, from: default_from_address, reply_to: sender&.email.presence,
         subject: @client ? "#{@brand.name} setup: #{item.title}" : "#{item.company.name}: #{item.title}")
  end

  # The intro to a client's setup plan (Onboarding::Intro). Replies go to
  # whoever sent it.
  # accept_url: for someone still invited, the link to accept their invitation,
  # shown in place of the link to the plan (they cannot sign in yet).
  def intro(user, company, sender, note, accept_url = nil)
    @accept_url = accept_url
    @user = user
    @company = company
    @sender = sender
    @note = note
    @brand = Brand.current
    @url = Onboarding::Intro.link
    @button_img = getting_started_button_url
    mail(to: user.email, from: default_from_address, reply_to: sender&.email.presence,
         subject: "Your #{@brand.name} setup plan is ready")
  end

  private

  # A picture of the Getting started button. On most screens it shows only a
  # compass and two numbers, so "click Getting started" alone left people
  # looking for words that are not there. Served by the web app (public/email).
  def getting_started_button_url = "#{@brand.app_url.to_s.chomp('/')}/email/getting-started-button.png"
end
