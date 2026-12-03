defmodule BorsNG.Worker.Poller do
  @moduledoc """
  Polling mode: reads from GitHub what its webhooks would have sent, for a
  bors that GitHub cannot reach. Off unless `BORS_POLLING` is true.

  Each tick, for every project, it makes these calls (see POLLING.md):

    1. `GET pulls?state=open` (100 a page). A PR it doesn't know is
       `opened`, a closed one open again is `reopened`, a new head sha is
       `synchronize`, a draft change is `converted_to_draft` or
       `ready_for_review`, and a new title, body or base is `edited`. An open
       patch missing from the list is fetched (`GET pulls/{n}`) and is
       `closed`.
    2. `GET issues/comments` since its mark, newest first, until it reaches
       the newest comment it has handled. Each new comment on a PR is an
       `issue_comment` `created`.

  Each event goes to `BorsNG.WebhookController.do_webhook/3` as the payload a
  webhook would carry, so commands, permissions and the PR handling are the
  webhook's own.

  The mark, the newest comment handled, is kept on the project, so a restart
  doesn't replay commands. Comments are handled in order and the mark moves
  after each one: a bors killed while handling a comment handles it again.
  An edited comment keeps its id, which the mark has passed, so it is not a
  command, as with webhooks, where an edit is not `created`. On its first read
  of a project, the poller only sets the mark and syncs the open PRs: old
  comments and PR bodies are not replayed.

  A rate limit (403 or 429) ends the tick for all projects, and the next one
  waits as long as GitHub asks (`retry-after`, or `x-ratelimit-reset`, or a
  minute), doubled for each tick in a row that hits a limit, up to an hour.
  Other failures are logged, and the next tick tries again; a tick never
  starts before the last one has ended.

  CI statuses don't come from here: the batcher and attemptor poll them every
  `BORS_POLL_PERIOD`, and `BORS_BATCH_POLL_PERIOD_SEC` sets how old a status
  check may get. Installations and repositories are synced every
  `BORS_POLLING_INSTALLATIONS_PERIOD`, as the admin page's button does.

  Reviews and review comments are not read: a command in either needs a
  webhook. Run with the App's webhook inactive, or each event is handled
  twice.
  """

  use GenServer

  import Ecto.Query

  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.GitHub
  alias BorsNG.GitHub.Pr
  alias BorsNG.WebhookController
  alias BorsNG.Worker.Syncer
  alias BorsNG.Worker.SyncerInstallation

  require Logger

  @name __MODULE__

  # GitHub's `since` is on `updated_at`, at second precision, and may be
  # strict. Reading from a minute before the mark costs nothing: the mark's
  # id drops what was handled.
  @since_slack_sec 60

  @max_backoff_ms 3_600_000

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: @name)
  end

  @spec enabled?() :: boolean
  def enabled? do
    Confex.get_env(:bors, :polling, false) == true
  end

  @impl true
  def init(:ok) do
    if enabled?() do
      unless Application.get_env(:bors, :is_test, false), do: send(self(), :tick)
      {:ok, %{installations_synced_at: nil, rate_limited_ticks: 0}}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:tick, state) do
    {delay, state} = tick(state)
    Process.send_after(self(), :tick, delay)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @doc """
  One round over every project. Returns the delay to the next round, in ms.
  """
  @spec tick(map) :: {pos_integer, map}
  def tick(state) do
    period = Confex.fetch_env!(:bors, :polling_period)
    state = maybe_sync_installations(state)

    result =
      Project
      |> Repo.all()
      |> Enum.reduce_while(:ok, fn project, :ok ->
        case poll_project(project.id) do
          {:rate_limited, _} = limited -> {:halt, limited}
          _ -> {:cont, :ok}
        end
      end)

    case result do
      {:rate_limited, seconds} ->
        ticks = state.rate_limited_ticks + 1
        delay = backoff_ms(period, seconds, ticks)
        Logger.warning("Poller: GitHub rate limit; next tick in #{div(delay, 1000)} s")
        {delay, %{state | rate_limited_ticks: ticks}}

      :ok ->
        {period, %{state | rate_limited_ticks: 0}}
    end
  end

  @doc """
  The wait after a rate limit: what GitHub asked for, doubled for each tick
  in a row that hit one, and never shorter than a tick or longer than an hour.
  """
  @spec backoff_ms(pos_integer, pos_integer, pos_integer) :: pos_integer
  def backoff_ms(period, seconds, ticks) do
    wait = seconds * 1000 * Integer.pow(2, min(ticks, 10) - 1)
    wait |> min(@max_backoff_ms) |> max(period)
  end

  @doc """
  Reads one project's PRs and comments, and handles what changed.
  """
  @spec poll_project(Project.id()) :: :ok | :error | {:rate_limited, pos_integer}
  def poll_project(project_id) do
    project = Repo.get!(Project, project_id)
    conn = Project.installation_project_connection(project_id, Repo)

    with {:ok, prs} <- GitHub.get_open_prs(conn),
         :ok <- sync_prs(project, conn, prs),
         :ok <- poll_comments(project, conn, prs) do
      :ok
    else
      {:error, :rate_limited, seconds} ->
        {:rate_limited, seconds}

      error ->
        Logger.warning("Poller: #{project.name}: #{inspect(error)}")
        :error
    end
  rescue
    e ->
      Logger.error([
        "Poller: project #{project_id} failed\n",
        Exception.format(:error, e, __STACKTRACE__)
      ])

      :error
  end

  # First read: take the PRs as they are, with no events.
  defp sync_prs(%Project{poll_comment_xref: nil} = project, _conn, prs) do
    Enum.each(prs, &Syncer.sync_patch(project.id, &1))
    :ok
  end

  defp sync_prs(project, conn, prs) do
    numbers = Enum.map(prs, & &1.number)

    known =
      from(p in Patch,
        where: p.project_id == ^project.id,
        where: p.open or p.pr_xref in ^numbers
      )
      |> Repo.all()
      |> Map.new(&{&1.pr_xref, &1})

    Enum.each(prs, fn pr ->
      known
      |> Map.get(pr.number)
      |> pr_events(pr)
      |> Enum.each(fn {action, changes} -> dispatch_pr(project, action, pr, changes) end)
    end)

    known
    |> Map.values()
    |> Enum.filter(&(&1.open and &1.pr_xref not in numbers))
    |> Enum.each(&close_patch(project, conn, &1))

    :ok
  end

  @doc """
  The `pull_request` actions that turn `patch`, as bors has it, into `pr`, as
  GitHub has it, with each action's `changes`.
  """
  @spec pr_events(Patch.t() | nil, Pr.t()) :: [{binary, map}]
  def pr_events(nil, _pr), do: [{"opened", %{}}]
  def pr_events(%Patch{open: false}, _pr), do: [{"reopened", %{}}]

  def pr_events(%Patch{} = patch, %Pr{} = pr) do
    edited =
      if patch.title != pr.title or patch.body != pr.body or patch.into_branch != pr.base_ref do
        changes =
          if patch.into_branch != pr.base_ref,
            do: %{"base" => %{"ref" => %{"from" => patch.into_branch}}},
            else: %{}

        [{"edited", changes}]
      else
        []
      end

    draft =
      cond do
        pr.draft and not patch.is_draft -> [{"converted_to_draft", %{}}]
        patch.is_draft and not pr.draft -> [{"ready_for_review", %{}}]
        true -> []
      end

    pushed = if patch.commit != pr.head_sha, do: [{"synchronize", %{}}], else: []

    edited ++ draft ++ pushed
  end

  defp close_patch(project, conn, patch) do
    case GitHub.get_pr_once(conn, patch.pr_xref) do
      {:ok, %Pr{state: :closed} = pr} ->
        dispatch_pr(project, "closed", pr, %{})

      {:ok, _still_open} ->
        :ok

      error ->
        Logger.warning(
          "Poller: #{project.name}##{patch.pr_xref} is no longer listed open, " <>
            "and reading it failed: #{inspect(error)}"
        )
    end
  end

  defp dispatch_pr(project, action, pr, changes) do
    payload = %{
      "action" => action,
      "repository" => %{"id" => project.repo_xref},
      "pull_request" => Pr.to_json(pr)
    }

    payload = if changes == %{}, do: payload, else: Map.put(payload, "changes", changes)
    dispatch(project, "pull_request", pr.number, action, payload)
  end

  defp poll_comments(%Project{poll_comment_xref: nil} = project, conn, _prs) do
    with {:ok, newest} <- GitHub.list_new_comments(conn, nil, nil) do
      case newest do
        [] -> save_mark(project, 0, nil)
        [comment | _] -> save_mark(project, comment.id, comment.created_at)
      end

      :ok
    end
  end

  defp poll_comments(project, conn, prs) do
    since = project.poll_comment_at && DateTime.add(project.poll_comment_at, -@since_slack_sec)
    drafts = Map.new(prs, &{&1.number, &1.draft})

    with {:ok, comments} <- GitHub.list_new_comments(conn, since, project.poll_comment_xref) do
      Enum.each(comments, fn comment ->
        if comment.id > project.poll_comment_xref do
          handle_comment(project, comment, drafts)
          save_mark(project, comment.id, comment.created_at)
        end
      end)

      :ok
    end
  end

  # The webhook only handles comments on PRs. The comment doesn't say whether
  # its issue is one, so look for the PR among the open ones and the patches.
  defp handle_comment(project, comment, drafts) do
    number = comment.issue_number

    pr? =
      Map.has_key?(drafts, number) or
        Repo.exists?(
          from(p in Patch, where: p.project_id == ^project.id and p.pr_xref == ^number)
        )

    if pr? do
      payload = %{
        "action" => "created",
        "repository" => %{"id" => project.repo_xref},
        "issue" => %{"number" => number, "pull_request" => %{}, "draft" => drafts[number]},
        "comment" => %{"user" => comment.user, "body" => comment.body || ""}
      }

      dispatch(project, "issue_comment", number, "comment #{comment.id}", payload)
    end
  end

  defp save_mark(project, id, created_at) do
    at = created_at && DateTime.truncate(created_at, :second)

    from(p in Project, where: p.id == ^project.id)
    |> Repo.update_all(set: [poll_comment_xref: id, poll_comment_at: at])
  end

  # A handler that raises is logged and passed over, as a webhook that fails
  # is not delivered again.
  defp dispatch(project, event, number, what, payload) do
    Logger.info("Poller: #{project.name}##{number} #{event} #{what}")
    WebhookController.do_webhook(%{body_params: payload}, "github", event)
  rescue
    e ->
      Logger.error([
        "Poller: #{project.name}##{number} #{event} #{what} failed\n",
        Exception.format(:error, e, __STACKTRACE__)
      ])
  end

  defp maybe_sync_installations(state) do
    now = System.monotonic_time(:millisecond)
    period = Confex.fetch_env!(:bors, :polling_installations_period)

    if is_nil(state.installations_synced_at) or now - state.installations_synced_at >= period do
      try do
        SyncerInstallation.synchronize_all_installations()
      rescue
        e -> Logger.error("Poller: installation sync failed: #{Exception.message(e)}")
      end

      %{state | installations_synced_at: now}
    else
      state
    end
  end
end
