defmodule BorsNG.Database.Repo.Migrations.AddProjectPollMark do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add(:poll_comment_xref, :bigint)
      add(:poll_comment_at, :utc_datetime)
    end
  end
end
