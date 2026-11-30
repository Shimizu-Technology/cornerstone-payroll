class HrTaskWriter
  def self.seed!(employee:, task_key:, source_type:, source_id:, module_switch_id:,
                 source_version: nil, owner_party: nil, due_on: nil, due_basis: nil)
    raise NotImplementedError
  end

  def self.complete!(task:, actor:, note: nil, status: "done", lock_version: nil)
    raise NotImplementedError
  end
end
