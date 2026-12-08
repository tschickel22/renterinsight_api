# frozen_string_literal: true

namespace :credit_applications do
  desc 'Write the step-by-step rules onto a credit application template: credit_applications:guided_rules[template_id]'
  task :guided_rules, [:template_id] => :environment do |_t, args|
    template = AgreementTemplate.find(args[:template_id])
    result = CreditApplications::GuidedRules.apply!(template)
    puts "Template #{template.id} (#{template.name}): #{result[:changed]} boxes updated"
  end
end

namespace :credit_applications do
  desc 'Make or refresh the platform standard Credit Application from a laid-out template: credit_applications:make_standard[source_template_id,owner_company_id]'
  task :make_standard, %i[source_id owner_id] => :environment do |_t, args|
    source = AgreementTemplate.find(args[:source_id])
    owner = Company.find(args[:owner_id])
    t = CreditApplications::StandardTemplate.build!(source: source, owner: owner)
    puts "Standard Credit Application: template #{t.id} (owner company #{owner.id}, from template #{source.id})"
  end
end
