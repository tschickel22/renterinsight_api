# frozen_string_literal: true

require 'rails_helper'

# Several vendors on one project, phase or template item (Tom, 2026-12-18).
RSpec.describe 'Several vendors on a project' do
  let(:company) { create(:company) }
  let(:actor) do
    User.create!(email: "pat-#{SecureRandom.hex(3)}@dealer.example", password: 'password123', first_name: 'Pat',
                 last_name: 'Manager', company_id: company.id, status: 'active')
  end
  let(:setter) { vendor('Smith Set-Up') }
  let(:electrician) { vendor('Volt Electric') }
  let(:plumber) { vendor('Flow Plumbing') }
  let(:project) { company.projects.create!(name: 'Diaz home', status: 'active') }
  let(:phase) { project.project_phases.create!(company: company, name: 'Set', position: 0, status: 'not_started') }
  let!(:task) { phase.project_phase_tasks.create!(company: company, name: 'Level home', position: 0) }
  let(:service) { ProjectAssignmentService.new(project, actor: actor) }

  before { allow(ContractorAssignmentNotifierJob).to receive_message_chain(:set, :perform_later) }

  def vendor(name) = Contractor.create!(company: company, name: name, status: 'active')
  def on(task) = task.reload.contractor_assignments.map { |a| a.contractor.name }.sort

  it 'keeps the first as the lead and gives everyone the unstarted tasks' do
    service.assign_phase(phase, { vendors: [setter, electrician] }, apply_to_tasks: true)
    expect(phase.reload.assigned_vendor_id).to eq(setter.id)
    expect(phase.assigned_vendor_ids).to eq([setter.id, electrician.id])
    expect(phase.assigned_vendors.map(&:name)).to eq(['Smith Set-Up', 'Volt Electric'])
    expect(on(task)).to eq(['Smith Set-Up', 'Volt Electric'])
  end

  it 'adds and removes one without disturbing the others' do
    service.assign_phase(phase, { vendors: [setter, electrician] }, apply_to_tasks: true)
    kept = task.reload.contractor_assignments.find_by(vendor_id: electrician.id).id
    described_service.assign_phase(phase.reload, { vendors: [electrician, plumber] }, apply_to_tasks: true)
    expect(on(task)).to eq(['Flow Plumbing', 'Volt Electric'])
    expect(task.contractor_assignments.find_by(vendor_id: electrician.id).id).to eq(kept)
  end

  def described_service = ProjectAssignmentService.new(project.reload, actor: actor)

  it 'leaves a task given to someone else alone, and one narrowed to part of the list narrowed' do
    other = phase.project_phase_tasks.create!(company: company, name: 'Skirting', position: 1)
    other.contractor_assignments.create!(contractor: plumber, company: company, status: 'assigned')
    service.assign_phase(phase, { vendors: [setter, electrician] }, apply_to_tasks: true)
    task.reload.contractor_assignments.find_by(vendor_id: electrician.id).destroy!

    described_service.assign_phase(phase.reload, { vendors: [setter, electrician, vendor('Ace')] }, apply_to_tasks: true)
    expect(on(other)).to eq(['Flow Plumbing'])
    expect(on(task)).to eq(['Smith Set-Up'])
  end

  it 'takes everyone off when the list is emptied' do
    service.assign_phase(phase, { vendors: [setter, electrician] }, apply_to_tasks: true)
    described_service.assign_phase(phase.reload, { vendors: [] }, apply_to_tasks: true)
    expect(phase.reload.assigned_vendor_ids).to eq([])
    expect(on(task)).to eq([])
  end

  it 'hands a whole project list down, and a new task gets all of them' do
    service.assign_project({ vendors: [setter, electrician] }, apply_to_phases: true)
    expect(phase.reload.assigned_vendor_ids).to eq([setter.id, electrician.id])
    added = phase.project_phase_tasks.create!(company: company, name: 'Steps', position: 2)
    described_service.inherit_for_new_task!(added)
    expect(on(added)).to eq(['Smith Set-Up', 'Volt Electric'])
  end

  it 'swaps only the lead when one vendor is named, as awarding a bid does' do
    service.assign_phase(phase, { vendors: [setter, electrician] }, apply_to_tasks: true)
    described_service.assign_phase(phase.reload, { vendor: plumber }, apply_to_tasks: true)
    expect(phase.reload.assigned_vendor_ids).to eq([plumber.id, electrician.id])
    expect(on(task)).to eq(['Flow Plumbing', 'Volt Electric'])
  end

  it 'finds projects and phases for every vendor on the list' do
    phase.update!(assigned_vendor_ids: [setter.id, electrician.id])
    expect(ProjectPhase.with_any_vendor([electrician.id])).to eq([phase])
    expect(ProjectPhase.with_any_vendor([plumber.id])).to be_empty
    expect(ProjectPhase.with_any_vendor([])).to be_empty
  end

  describe 'a template' do
    let(:template) { company.project_templates.create!(name: 'Set-up', default_vendor_ids: [setter.id, electrician.id]) }

    before do
      template.project_template_phases.create!(name: 'Set', position: 0, default_tasks: [
        { 'name' => 'Level home' },
        { 'name' => 'Pipes', 'default_vendor_ids' => [plumber.id, electrician.id] },
        { 'name' => 'Saved before lists', 'default_vendor_id' => plumber.id }
      ])
    end

    it 'builds the project with every default vendor' do
      built = template.reload.create_project!(company: company, created_by: actor)
      level, pipes, old = built.project_phases.first.project_phase_tasks.order(:position).to_a
      expect(built.assigned_vendor_ids).to eq([setter.id, electrician.id])
      expect(on(level)).to eq(['Smith Set-Up', 'Volt Electric'])
      expect(on(pipes)).to eq(['Flow Plumbing', 'Volt Electric'])
      expect(on(old)).to eq(['Flow Plumbing'])
    end

    it 'flags the one who left and still gives the work to the others' do
      electrician.update!(status: 'inactive')
      built = template.reload.create_project!(company: company, created_by: actor)
      expect(built.assigned_vendor_ids).to eq([setter.id])
      expect(built.assignment_issues.map { |i| i['name'] }.uniq).to eq(['Volt Electric'])
    end

    it 'copies the list when duplicated' do
      expect(template.duplicate!.default_vendor_ids).to eq([setter.id, electrician.id])
    end
  end
end
