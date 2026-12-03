defmodule BorsNG.Worker.PollerTest do
  use BorsNG.Worker.TestCase

  alias BorsNG.Database.Batch
  alias BorsNG.Database.Installation
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.Database.LinkUserProject
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.Database.User
  alias BorsNG.GitHub
  alias BorsNG.GitHub.Pr
  alias BorsNG.Worker.Poller

  @conn {{:installation, 31}, 13}
  @ghost %{"id" => 23, "login" => "ghost", "avatar_url" => "U"}

  setup do
    installation = Repo.insert!(%Installation{installation_xref: 31})

    project =
      Repo.insert!(%Project{
        installation_id: installation.id,
        repo_xref: 13,
        name: "example/project"
      })

    user = Repo.insert!(%User{user_xref: 23, login: "ghost"})
    Repo.insert!(%LinkUserProject{user_id: user.id, project_id: project.id})

    {:ok, project: project}
  end

  defp pr(number, opts \\ []) do
    %Pr{
      number: number,
      title: Keyword.get(opts, :title, "T"),
      body: Keyword.get(opts, :body, "B"),
      state: Keyword.get(opts, :state, :open),
      base_ref: "master",
      head_sha: Keyword.get(opts, :head_sha, "C"),
      head_ref: "feature",
      head_repo_id: 13,
      base_repo_id: 13,
      user: %GitHub.User{id: 23, login: "ghost", avatar_url: "U"},
      merged: Keyword.get(opts, :merged, false),
      draft: Keyword.get(opts, :draft, false)
    }
  end

  defp comment(id, number, body) do
    %{
      id: id,
      issue_number: number,
      user: @ghost,
      body: body,
      created_at: ~U[2026-12-03 10:00:00Z]
    }
  end

  defp put_github(pulls, comments) do
    GitHub.ServerMock.put_state(%{
      @conn => %{
        branches: %{},
        commits: %{},
        comments: Map.new(pulls, &{&1.number, []}),
        pulls: Map.new(pulls, &{&1.number, &1}),
        issue_comments: comments,
        statuses: %{},
        files: %{}
      }
    })
  end

  defp add_comment(comment) do
    state = GitHub.ServerMock.get_state()
    state = update_in(state, [@conn, :issue_comments], &(&1 ++ [comment]))
    GitHub.ServerMock.put_state(state)
  end

  defp replies(number), do: get_in(GitHub.ServerMock.get_state(), [@conn, :comments, number])

  defp patch!(project, number, attrs) do
    Repo.insert!(
      struct(
        %Patch{
          project_id: project.id,
          pr_xref: number,
          title: "T",
          body: "B",
          commit: "C",
          into_branch: "master",
          open: true
        },
        attrs
      )
    )
  end

  defp drain(project) do
    _ = :sys.get_state(BorsNG.Worker.Batcher.Registry.get(project.id))
    _ = :sys.get_state(BorsNG.Worker.Attemptor.Registry.get(project.id))
    _ = :sys.get_state(BorsNG.Worker.BranchDeleter)
  end

  describe "comments" do
    test "the first poll sets the mark and does not replay old comments", %{project: project} do
      patch!(project, 1, is_draft: true)
      put_github([pr(1, draft: true)], [comment(100, 1, "bors r+")])

      assert :ok == Poller.poll_project(project.id)

      assert replies(1) == []
      assert %{poll_comment_xref: 100} = Repo.get!(Project, project.id)
    end

    test "a new comment is handled once, and again after a restart is not", %{project: project} do
      patch!(project, 1, is_draft: true)
      put_github([pr(1, draft: true)], [comment(100, 1, "old")])
      :ok = Poller.poll_project(project.id)

      # An r+ on a draft is refused with a reply: one reply per handling.
      add_comment(comment(101, 1, "bors r+"))
      assert :ok == Poller.poll_project(project.id)
      assert [reply] = replies(1)
      assert reply =~ "is a draft"

      assert :ok == Poller.poll_project(project.id)
      assert [_] = replies(1)

      # A restart keeps nothing but the database; the mark is there.
      assert %{poll_comment_xref: 101} = Repo.get!(Project, project.id)

      {:ok, state} =
        with_polling(fn -> Poller.init(:ok) end)

      {_delay, _state} =
        Poller.tick(%{state | installations_synced_at: System.monotonic_time(:millisecond)})

      assert [_] = replies(1)
    end

    test "an edited comment is not a command", %{project: project} do
      patch!(project, 1, is_draft: true)
      put_github([pr(1, draft: true)], [comment(100, 1, "looks good")])
      :ok = Poller.poll_project(project.id)

      state = GitHub.ServerMock.get_state()

      GitHub.ServerMock.put_state(
        put_in(state, [@conn, :issue_comments], [comment(100, 1, "bors r+")])
      )

      assert :ok == Poller.poll_project(project.id)
      assert replies(1) == []
    end

    test "a repository with no comments yet handles its first one", %{project: project} do
      patch!(project, 1, is_draft: true)
      put_github([pr(1, draft: true)], [])
      :ok = Poller.poll_project(project.id)
      assert %{poll_comment_xref: 0} = Repo.get!(Project, project.id)

      add_comment(comment(5, 1, "bors r+"))
      :ok = Poller.poll_project(project.id)
      assert [_] = replies(1)
    end

    test "a comment on an issue that is not a PR is ignored", %{project: project} do
      put_github([], [comment(100, 7, "old")])
      :ok = Poller.poll_project(project.id)

      add_comment(comment(101, 8, "bors r+"))
      assert :ok == Poller.poll_project(project.id)
      assert %{poll_comment_xref: 101} = Repo.get!(Project, project.id)
      refute Repo.get_by(Patch, project_id: project.id, pr_xref: 8)
    end
  end

  describe "pull requests" do
    setup %{project: project} do
      project
      |> Project.changeset_poll_mark(%{poll_comment_xref: 0})
      |> Repo.update!()

      :ok
    end

    test "a new head drops the PR from its waiting batch", %{project: project} do
      patch = patch!(project, 1, [])

      batch =
        Repo.insert!(%Batch{
          project_id: project.id,
          state: :waiting,
          into_branch: "master",
          last_polled: DateTime.to_unix(DateTime.utc_now(), :second)
        })

      Repo.insert!(%LinkPatchBatch{patch_id: patch.id, batch_id: batch.id, reviewer: "ghost"})
      put_github([pr(1, head_sha: "D")], [])

      assert :ok == Poller.poll_project(project.id)
      drain(project)

      assert Repo.get!(Patch, patch.id).commit == "D"
      assert Repo.all(from(l in LinkPatchBatch, where: l.patch_id == ^patch.id)) == []
    end

    test "an unknown open PR is opened, and its body runs as a command", %{project: project} do
      put_github([pr(2, draft: true, body: "bors r+")], [])

      assert :ok == Poller.poll_project(project.id)

      assert %Patch{open: true, is_draft: true} =
               Repo.get_by(Patch, project_id: project.id, pr_xref: 2)

      assert [reply] = replies(2)
      assert reply =~ "is a draft"
    end

    test "a title change is synced", %{project: project} do
      patch = patch!(project, 1, [])
      put_github([pr(1, title: "U")], [])

      assert :ok == Poller.poll_project(project.id)
      assert Repo.get!(Patch, patch.id).title == "U"
    end

    test "an open patch whose PR closed is closed", %{project: project} do
      patch = patch!(project, 1, [])
      put_github([pr(1, state: :closed, merged: true)], [])

      assert :ok == Poller.poll_project(project.id)
      drain(project)
      refute Repo.get!(Patch, patch.id).open
    end

    test "a closed patch whose PR is open again is reopened", %{project: project} do
      patch = patch!(project, 1, open: false)
      put_github([pr(1, head_sha: "E")], [])

      assert :ok == Poller.poll_project(project.id)
      assert %Patch{open: true, commit: "E"} = Repo.get!(Patch, patch.id)
    end

    test "pr_events/2 sends nothing for an unchanged PR" do
      patch = %Patch{open: true, title: "T", body: "B", into_branch: "master", commit: "C"}
      assert Poller.pr_events(patch, pr(1)) == []

      assert [{"edited", %{"base" => %{"ref" => %{"from" => "old"}}}}, {"synchronize", %{}}] =
               Poller.pr_events(%{patch | into_branch: "old"}, pr(1, head_sha: "D"))

      assert [{"converted_to_draft", %{}}] = Poller.pr_events(patch, pr(1, draft: true))
    end
  end

  describe "rate limits" do
    test "a rate limit ends the poll with GitHub's wait", %{project: project} do
      put_github([], [])
      state = GitHub.ServerMock.get_state()
      GitHub.ServerMock.put_state(Map.put(state, :rate_limited, 120))

      assert {:rate_limited, 120} == Poller.poll_project(project.id)

      synced = System.monotonic_time(:millisecond)
      state = %{installations_synced_at: synced, rate_limited_ticks: 0}
      {delay, state} = with_polling(fn -> Poller.tick(state) end)
      assert delay == 120_000
      {delay, _state} = with_polling(fn -> Poller.tick(state) end)
      assert delay == 240_000
    end

    test "the wait is never shorter than a tick nor longer than an hour" do
      assert Poller.backoff_ms(60_000, 1, 1) == 60_000
      assert Poller.backoff_ms(60_000, 3_000, 5) == 3_600_000
    end

    test "the wait follows GitHub's headers" do
      env = fn headers -> %Tesla.Env{status: 403, headers: headers} end

      assert GitHub.Server.rate_limit_wait_sec(env.([{"retry-after", "30"}])) == 30

      assert GitHub.Server.rate_limit_wait_sec(
               env.([{"x-ratelimit-remaining", "0"}, {"x-ratelimit-reset", "1090"}]),
               1000
             ) == 90

      assert GitHub.Server.rate_limit_wait_sec(env.([])) == 60
    end
  end

  describe "configuration" do
    test "with polling off, the poller does not start" do
      assert Poller.start_link() == :ignore
      assert Process.whereis(Poller) == nil
    end

    test "BORS_BATCH_POLL_PERIOD_SEC replaces the project's batch poll period" do
      project = %Project{batch_poll_period_sec: 1800}
      assert Project.batch_poll_period_sec(project) == 1800

      previous = Application.get_env(:bors, :batch_poll_period_sec)
      Application.put_env(:bors, :batch_poll_period_sec, 30)
      on_exit(fn -> Application.put_env(:bors, :batch_poll_period_sec, previous) end)
      assert Project.batch_poll_period_sec(project) == 30
    end

    test "Pr.to_json/1 gives back the same PR" do
      pr = pr(3, draft: true, merged: true, state: :closed)
      assert Pr.from_json!(Pr.to_json(pr)) == pr
    end
  end

  defp with_polling(fun) do
    previous = Application.get_env(:bors, :polling)
    Application.put_env(:bors, :polling, true)

    try do
      fun.()
    after
      Application.put_env(:bors, :polling, previous)
    end
  end
end
