# frozen_string_literal: true

namespace :credit_applications do
  desc 'Write the step-by-step rules onto a credit application template: credit_applications:guided_rules[template_id]'
  task :guided_rules, [:template_id] => :environment do |_t, args|
    template = AgreementTemplate.find(args[:template_id])
    result = CreditApplications::GuidedRules.apply!(template)
    puts "Template #{template.id} (#{template.name}): #{result[:changed]} boxes updated"
  end
end
