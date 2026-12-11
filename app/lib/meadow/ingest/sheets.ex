defmodule Meadow.Ingest.Sheets do
  @moduledoc """
  API for Ingest Sheets
  """
  import Ecto.Query, warn: false
  alias Meadow.Data.Schemas.{ActionState, FileSet, Work}
  alias Meadow.Data.Works
  alias Meadow.Ingest.Schemas.{Progress, Project, Row, Sheet}
  alias Meadow.Pipeline
  alias Meadow.Repo
  alias Meadow.Utils.MapList

  require Logger

  @doc """
  Creates a sheet.

  ## Examples

      iex> create_ingest_sheet_row(%{field: value})
      {:ok, %Sheet{}}

      iex> create_ingest_sheet_row(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def create_ingest_sheet(attrs \\ %{}) do
    %Sheet{}
    |> Sheet.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Updates a sheet.

  ## Examples
      iex> update_sheet(sheet, %{field: new_value})
      {:ok, %Sheet{}}

      iex> update_sheet(sheet, %{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def update_ingest_sheet(%Sheet{} = ingest_sheet, attrs) do
    ingest_sheet
    |> Sheet.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Updates the AI cost for a sheet by a given delta.

  ## Examples
      iex> cost_delta(sheet, 10.0)
      :ok

      iex> cost_delta(sheet_id, -5.0)
      :ok
  """
  def cost_delta(%Sheet{} = ingest_sheet, delta) do
    cost_delta(ingest_sheet.id, delta)
  end

  def cost_delta(sheet_id, delta) when is_binary(sheet_id) do
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL lock_timeout = '30s'")

      locked_sheet =
        from(s in Sheet, where: s.id == ^sheet_id, lock: "FOR UPDATE")
        |> Repo.one!()

      locked_sheet
      |> Sheet.changeset(%{ai_cost_actual: (locked_sheet.ai_cost_actual || 0.0) + delta})
      |> Repo.update!()
    end)
  end

  @doc """
  Deletes an Sheet.
  Set the status to 'DELETED' and send a notification before deleting
  ## Examples

      iex> delete_sheet(sheet)
      {:ok, %Sheet{}}

      iex> delete_sheet(sheet)
      {:error, %Ecto.Changeset{}}

  """
  def delete_ingest_sheet(%Sheet{} = ingest_sheet) do
    with {:ok, ingest_sheet} <- update_ingest_sheet_status(ingest_sheet, "deleted") do
      ingest_sheet
      |> Repo.delete()
    end
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking sheet changes.

  ## Examples

      iex> change_sheet(sheet)
      %Ecto.Changeset{source: %Sheet{}}

  """
  def change_ingest_sheet(%Sheet{} = sheet) do
    Sheet.changeset(sheet, %{})
  end

  @doc """
  Get an ingest sheet by its title

  ## Examples

    iex> get_ingest_sheet_by_title("sheet title")
    %Sheet{title: "sheet title"}

    iex> get_ingest_sheet_by_title("does not exist")
    nil
  """
  def get_ingest_sheet_by_title(title) do
    from(s in Sheet, where: s.title == ^title)
    |> with_state()
    |> Repo.one()
  end

  @doc """
  Returns the list of ingest_sheets in a project.

  ## Examples

      iex> list_ingest_sheets()
      [%Sheet{}, ...]

  """
  def list_ingest_sheets(project) do
    Sheet
    |> where([ingest_sheet], ingest_sheet.project_id == ^project.id)
    |> with_state()
    |> Repo.all()
  end

  @doc """
  Returns the list of all ingest_sheets in all projects.
  ## Examples
      iex> list_all_ingest_sheets()
      [%Sheet{}, ...]
  """
  def list_all_ingest_sheets do
    Sheet
    |> with_state()
    |> Repo.all()
  end

  @doc """
  Gets a single sheet.

  Raises `Ecto.NoResultsError` if the Sheet does not exist.

  ## Examples

      iex> get_ingest_sheet!(123)
      %Sheet{}

      iex> get_ingest_sheet!(456)
      ** (Ecto.NoResultsError)

  """
  def get_ingest_sheet!(id) do
    Sheet
    |> with_state()
    |> Repo.get!(id)
  end

  @doc """
  Gets an ingest sheet with its project preloaded
  """

  def get_ingest_sheet_with_project!(id) do
    Sheet
    |> where([ingest_sheet], ingest_sheet.id == ^id)
    |> preload([:project, :state])
    |> Repo.one()
  end

  @doc """
  Updates a sheet's status.

  ## Examples
      iex> update_ingest_sheet_status(sheet, %{status: "valid"})
      {:ok, %Sheet{}}

      iex> update_ingest_sheet_status(sheet, %{status: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def update_ingest_sheet_status(%Sheet{} = ingest_sheet, status) do
    ingest_sheet
    |> Sheet.status_changeset(%{status: status})
    |> Repo.update()
  end

  def update_ingest_sheet_status({:ok, %Sheet{} = ingest_sheet}, status) do
    update_ingest_sheet_status(ingest_sheet, status)
  end

  # A full validation run takes well under a minute, so a sheet that has been
  # "validating" this long belongs to a run that died with its node
  @validation_stale_after_seconds 15 * 60

  @doc """
  Atomically moves a sheet from "uploaded" to "validating", so only one validation
  run can own it. A sheet left "validating" by a run that never finished can be
  claimed again once it has been in that status for #{div(@validation_stale_after_seconds, 60)} minutes.

  Returns `:ok` if the caller now owns the validation run, or `:already_validating`
  if another run owns it or the sheet is not awaiting validation.
  """
  def claim_ingest_sheet_for_validation(sheet_id) do
    now = DateTime.utc_now()
    stale_before = DateTime.add(now, -@validation_stale_after_seconds, :second)

    from(s in Sheet,
      where: s.id == ^sheet_id,
      where:
        s.status == "uploaded" or
          (s.status == "validating" and s.updated_at < ^stale_before)
    )
    |> Repo.update_all(set: [status: "validating", updated_at: now])
    |> case do
      {1, _} -> :ok
      {0, _} -> :already_validating
    end
  end

  @doc """
  Returns a sheet still marked "validating" to "uploaded", so it can be validated
  again. Used when a validation run ends without reaching a final status.
  """
  def release_ingest_sheet_validation(sheet_id) do
    from(s in Sheet, where: s.id == ^sheet_id and s.status == "validating")
    |> Repo.update_all(set: [status: "uploaded", updated_at: DateTime.utc_now()])
    |> elem(0)
  end

  @doc """
  Gets the list of states for a single sheet.

  ## Examples

      iex> get_sheet_validation_state(123)
      [
        %{ title: "overall", value: "pending" }
      ]
  """
  def get_sheet_validation_state(id) do
    from(s in Meadow.Ingest.Schemas.SheetState, where: s.sheet_id == ^id, order_by: s.name)
    |> Repo.all()
  end

  @doc """
  Retrieves aggregate completion statistics for the validation step of one or more ingest sheets.
  """
  def get_sheet_validation_progress(id) when is_binary(id),
    do: Map.get(get_sheet_validation_progress([id]), id)

  def get_sheet_validation_progress(ids) when is_list(ids) do
    result = list_ingest_sheet_row_counts(ids)

    tally = fn %{state: state, count: count}, acc ->
      if state === "pending", do: acc, else: count + acc
    end

    update_state = fn {id, states} ->
      total = states |> Enum.reduce(0, fn %{count: count}, acc -> acc + count end)
      complete = states |> Enum.reduce(0, tally)
      pct = complete / total * 100
      {id, %{states: states, total: total, percent_complete: pct}}
    end

    ids
    |> Enum.map(fn id ->
      {id, %{states: [], total: 0, percent_complete: 0.0}}
    end)
    |> Enum.into(%{})
    |> Map.merge(
      result
      |> Enum.map(update_state)
      |> Enum.into(%{})
    )
  end

  @doc """
  Changes the validation state of an Sheet Event
  """
  def change_ingest_sheet_validation_state(%Sheet{} = ingest_sheet, updates) do
    new_state =
      get_sheet_validation_state(ingest_sheet.id)
      |> MapList.merge(:name, :state, updates)
      |> Enum.map(fn
        %Meadow.Ingest.Schemas.SheetState{name: name, state: state} -> %{name: name, state: state}
        other -> other
      end)

    ingest_sheet
    |> Sheet.changeset(%{state: new_state})
    |> Repo.update()
  end

  def change_ingest_sheet_validation_state!(%Sheet{} = ingest_sheet, updates) do
    case change_ingest_sheet_validation_state(ingest_sheet, updates) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  @doc """
  Add file level error message to ingest sheet's errors array

  ## Examples

  iex>  add_file_validation_errors_to_ingest_sheet(sheet, errors)
  {:ok, %Sheet{}}

  iex> add_file_validation_errors_to_ingest_sheet(sheet, errors)
  {:error, %Ecto.Changeset{}}
  """
  def add_file_validation_errors_to_ingest_sheet(%Sheet{} = ingest_sheet, errors) do
    ingest_sheet
    |> Sheet.file_errors_changeset(%{file_errors: ingest_sheet.file_errors ++ errors})
    |> Repo.update()
  end

  @doc """
  Returns row counts for one or more Sheets grouped by state
  """
  def list_ingest_sheet_row_counts(ids) when is_list(ids) do
    aggregate = fn rows ->
      rows |> Enum.map(fn [_sheet_id, state, count] -> %{state: state, count: count} end)
    end

    ids = ids |> Enum.uniq()

    Row
    |> select([row], [row.sheet_id, row.state, count(row)])
    |> where([row], row.sheet_id in ^ids)
    |> group_by([row], [row.sheet_id, row.state])
    |> order_by([row], asc: row.sheet_id, asc: row.state)
    |> Meadow.Repo.all()
    |> Enum.chunk_by(fn [sheet_id, _, _] -> [sheet_id] end)
    |> Enum.map(fn rows ->
      {
        rows |> List.first() |> List.first(),
        aggregate.(rows)
      }
    end)
    |> Enum.into(%{})
  end

  def list_ingest_sheet_row_counts(sheet_id) when is_binary(sheet_id) do
    case Map.get(list_ingest_sheet_row_counts([sheet_id]), sheet_id) do
      nil -> []
      other -> other
    end
  end

  def list_ingest_sheet_row_counts(%Sheet{} = sheet) do
    list_ingest_sheet_row_counts(sheet.id)
  end

  def list_ingest_sheet_row_success_fail(id) do
    Row
    |> select([row], {row.state, count(row)})
    |> where([row], row.sheet_id == ^id)
    |> group_by([row], [row.state])
    |> order_by([row], asc: row.state)
    |> Meadow.Repo.all()
    |> Enum.map(fn {state, count} -> {String.to_atom(state), count} end)
    |> Enum.into(%{pass: 0, fail: 0})
  end

  def list_ingest_sheet_works(ingest_sheet, limit \\ nil)

  def list_ingest_sheet_works(%Sheet{} = ingest_sheet, limit) do
    ingest_sheet.id
    |> list_ingest_sheet_works(limit)
  end

  def list_ingest_sheet_works(sheet_id, limit) do
    from(w in Work,
      where: w.ingest_sheet_id == ^sheet_id,
      limit: ^limit
    )
    |> Repo.all()
    |> Works.add_representative_image()
  end

  def work_count(%{} = ingest_sheet), do: work_count(ingest_sheet.id)

  def work_count(sheet_id) do
    from(w in Work,
      where: w.ingest_sheet_id == ^sheet_id,
      select: count(w.ingest_sheet_id)
    )
    |> Repo.one()
  end

  def file_set_count(%Sheet{} = ingest_sheet), do: file_set_count(ingest_sheet.id)

  def file_set_count(sheet_id) do
    from(w in Work,
      left_join: f in assoc(w, :file_sets),
      where: w.ingest_sheet_id == ^sheet_id
    )
    |> Repo.aggregate(:count)
  end

  def appended_file_set_count(%Sheet{} = ingest_sheet),
    do: appended_file_set_count(ingest_sheet.id)

  def appended_file_set_count(sheet_id) do
    from(r in Row,
      as: :row,
      where: r.sheet_id == ^sheet_id,
      where:
        exists(
          from(f in Meadow.Ingest.Schemas.RowField,
            where: f.row_id == parent_as(:row).id,
            where: f.header == "add_to_existing",
            where: fragment("lower(?)", f.value) in ["true", "yes", "1", "on"]
          )
        )
    )
    |> Repo.aggregate(:count)
  end

  def ingest_errors(%Sheet{} = ingest_sheet), do: ingest_errors(ingest_sheet.id)

  def ingest_errors(sheet_id) do
    row_errors =
      from([entry: entry, row: row] in row_action_states(sheet_id),
        where: entry.outcome in ["error", "skipped"],
        select: %{
          row_number: row.row,
          row_id: row.id,
          accession_number: row.file_set_accession_number,
          id: entry.object_id,
          action: entry.action,
          outcome: entry.outcome,
          errors: entry.notes
        }
      )

    file_set_errors =
      from([entry: entry, row: row] in file_set_action_states(sheet_id),
        where: entry.outcome in ["error", "skipped"],
        select: %{
          row_number: row.row,
          row_id: row.id,
          accession_number: row.file_set_accession_number,
          id: entry.object_id,
          action: entry.action,
          outcome: entry.outcome,
          errors: entry.notes
        }
      )

    query = from(row_errors, union_all: ^file_set_errors)

    error_rows = from(q in subquery(query), order_by: q.row_number) |> Repo.all()
    fields_by_row = row_fields(Enum.map(error_rows, & &1.row_id))

    Enum.map(error_rows, fn error_row ->
      Map.merge(
        error_row,
        fields_by_row
        |> Map.get(error_row.row_id, [])
        |> Enum.map(fn field -> {field.header |> String.to_atom(), field.value} end)
        |> Enum.into(%{})
      )
      |> Map.delete(:row_id)
    end)
  end

  # header/value pairs for a set of rows, keyed by row id and in column order
  defp row_fields([]), do: %{}

  defp row_fields(row_ids) do
    from(f in Meadow.Ingest.Schemas.RowField,
      where: f.row_id in ^row_ids,
      order_by: [asc: f.row_id, asc: f.position]
    )
    |> Repo.all()
    |> Enum.group_by(& &1.row_id)
  end

  @doc """
  Retries every failed file set in an ingest sheet.

  Each file set is handed to `Meadow.Pipeline.retry/1`, which clears its failed
  action states and restarts it from the action that failed. A sheet that had
  already been closed out is reopened so it gets re-evaluated for completeness
  once the retried file sets finish.

  Returns `{:ok, file_set_ids}` listing the file sets that were actually
  restarted.
  """
  def retry_failed_file_sets(%Sheet{} = sheet) do
    retried =
      sheet.id
      |> failed_file_set_ids()
      |> Enum.filter(&match?({:ok, _action}, Pipeline.retry(&1)))

    Logger.info("Retrying #{length(retried)} failed file sets in ingest sheet #{sheet.id}")

    # Reopening after the retries, not before: `Pipeline.retry/1` resets each
    # row's failed progress entries to "pending" on its way through, so by the
    # time the sheet is back to "approved" there's nothing left for
    # `check_sheet_for_completeness/1` to immediately close it out on.
    reopen(sheet)

    {:ok, retried}
  end

  @doc """
  The ids of every file set in an ingest sheet with at least one failed action
  state, in sheet row order.
  """
  def failed_file_set_ids(sheet_id) do
    # The row number rides along in the select because `SELECT DISTINCT` can only
    # order by columns it selects; one file set belongs to one row, so the pair is
    # as distinct as the id alone.
    from(a in ActionState,
      join: f in FileSet,
      on: f.id == a.object_id,
      join: r in Row,
      on: r.file_set_id == f.id,
      where: r.sheet_id == ^sheet_id and a.outcome == "error",
      order_by: [asc: r.row],
      distinct: true,
      select: {r.row, f.id}
    )
    |> Repo.all()
    |> Enum.map(&elem(&1, 1))
  end

  # A sheet that's still "approved" is mid-ingest and stays that way; one that
  # has already been marked complete goes back so the progress sweep picks it up.
  defp reopen(%Sheet{status: status} = sheet) when status in ["completed", "completed_error"],
    do: update_ingest_sheet_status(sheet, "approved")

  defp reopen(%Sheet{} = sheet), do: {:ok, sheet}

  @doc "Adds the state preload to an ingest sheet query"
  def with_state(queryable \\ Sheet), do: preload(queryable, :state)

  def sheet_has_errors_query(sheet_id) do
    row_errors =
      from([entry: entry, row: row] in row_action_states(sheet_id),
        where: entry.outcome in ["error", "skipped"],
        select: entry.object_id
      )

    file_set_errors =
      from([entry: entry, row: row] in file_set_action_states(sheet_id),
        where: entry.outcome in ["error", "skipped"],
        select: entry.object_id
      )

    from(row_errors, distinct: true, union_all: ^file_set_errors)
  end

  def row_action_states(sheet_id) do
    from(a in ActionState,
      as: :entry,
      join: r in Row,
      as: :row,
      on: r.id == a.object_id,
      where: r.sheet_id == ^sheet_id
    )
  end

  def file_set_action_states(sheet_id) do
    from(a in ActionState,
      as: :entry,
      join: f in FileSet,
      on: f.id == a.object_id,
      join: w in Work,
      on: w.id == f.work_id,
      join: r in Row,
      as: :row,
      on: r.file_set_accession_number == f.accession_number,
      where: w.ingest_sheet_id == ^sheet_id
    )
  end

  @doc "Composable query to add sheet_title and project_title to works"
  def works_with_sheets(query \\ Work) do
    from w in query,
      left_join: s in Sheet,
      on: s.id == w.ingest_sheet_id,
      left_join: p in Project,
      on: s.project_id == p.id,
      select_merge: %{
        extra_index_fields: %{
          sheet: %{id: s.id, title: s.title},
          project: %{id: p.id, title: p.title}
        }
      }
  end

  def find_state(ingest_sheet, key \\ "overall"), do: Sheet.find_state(ingest_sheet, key)

  def list_ingest_sheets_by_status(status) do
    with status_string <- to_string(status) do
      from(s in Sheet, where: s.status == ^status_string)
      |> with_state()
      |> Repo.all()
    end
  end

  def list_recently_updated(seconds) do
    since = DateTime.utc_now() |> DateTime.add(-seconds, :second)

    from(s in Sheet,
      where: s.updated_at >= ^since
    )
    |> with_state()
    |> Repo.all()
  end

  def update_completed_sheets do
    from(s in Sheet, where: s.status == "approved")
    |> with_state()
    |> Repo.all()
    |> Enum.each(&check_sheet_for_completeness/1)
  end

  def check_sheet_for_completeness(%Sheet{} = sheet) do
    sheet_statuses =
      from(r in Row,
        join: p in Progress,
        on: r.id == p.row_id,
        select: [p.status],
        where: r.sheet_id == ^sheet.id,
        distinct: true
      )
      |> Repo.all()
      |> List.flatten()
      |> Enum.sort()

    case sheet_statuses do
      ["ok"] -> update_ingest_sheet_status(sheet, "completed")
      ["error" | _] -> update_ingest_sheet_status(sheet, "completed_error")
      _ -> {:ok, sheet}
    end
  end
end
