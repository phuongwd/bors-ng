defmodule BorsNG.Database.Repo.Migrations.AddPatchPolledCommit do
  use Ecto.Migration

  # The head the poller last read and handled for a patch. Only the poller
  # writes it; a sync moves `commit`, never this. Existing patches start at
  # their current head.
  def up do
    alter table(:patches) do
      add(:polled_commit, :string)
    end

    flush()
    execute("UPDATE patches SET polled_commit = commit")
  end

  def down do
    alter table(:patches) do
      remove(:polled_commit)
    end
  end
end
