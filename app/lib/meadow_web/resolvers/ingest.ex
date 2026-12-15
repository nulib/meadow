defmodule MeadowWeb.Resolvers.Ingest do
  @moduledoc """
  Absinthe GraphQL query resolver for Ingest Context

  """
  alias Meadow.Config
  alias Meadow.Data.ActionStates
  alias Meadow.Data.Schemas.ActionState
  alias Meadow.Ingest.{AIPreview, Projects, Rows, Sheets, SheetsToWorks}
  alias Meadow.Ingest.Sheets
  alias Meadow.Ingest.Validator
  alias Meadow.Roles
  alias Meadow.Utils.{AWS, ChangesetErrors}

  require Logger

  def projects(_, args, _) do
    {:ok, Projects.list_projects(args)}
  end

  def project(_, %{id: id}, _) do
    {:ok, Projects.get_project!(id)}
  end

  def create_project(_, args, _) do
    case Projects.create_project(args) do
      {:error, changeset} ->
        {:error,
         message: "Could not create project", details: ChangesetErrors.humanize_errors(changeset)}

      {:ok, project} ->
        Config.ingest_bucket()
        |> AWS.create_s3_folder(project.folder)

        {:ok, project}
    end
  end

  def update_project(_, args, _) do
    project = Projects.get_project!(args[:id])

    case Projects.update_project(project, args) do
      {:error, changeset} ->
        {:error,
         message: "Could not update project", details: ChangesetErrors.humanize_errors(changeset)}

      {:ok, project} ->
        {:ok, project}
    end
  end

  def delete_project(_, args, _) do
    project = Projects.get_project!(args[:project_id])

    case Projects.delete_project(project) do
      {:error, changeset} ->
        {
          :error,
          message: "Could not delete project", details: ChangesetErrors.humanize_errors(changeset)
        }

      {:ok, project} ->
        {:ok, project}
    end
  end

  def search_projects(_, %{query: query}, _) do
    {:ok, Projects.search(query)}
  end

  def ingest_sheet(_, %{id: id}, _) do
    {:ok, Sheets.get_ingest_sheet!(id)}
  end

  def ingest_sheet_validation_progress(_, %{id: id}, _) do
    {:ok, Sheets.get_sheet_validation_progress([id]) |> Map.get(id)}
  end

  def ingest_sheet_validations(_, _, _) do
    {:ok, %{validations: [%{id: "sheet", object: %{errors: [], status: "pending"}}]}}
  end

  def retry_ingest_sheet(_, %{sheet_id: sheet_id}, _) do
    sheet = Sheets.get_ingest_sheet!(sheet_id)

    case Sheets.retry_failed_file_sets(sheet) do
      {:ok, []} ->
        {:error, message: "Ingest sheet #{sheet_id} has no failed file sets to retry"}

      {:ok, _retried} ->
        {:ok, Sheets.get_ingest_sheet!(sheet_id)}
    end
  end

  def validate_ingest_sheet(_, %{sheet_id: sheet_id} = _args, %{context: %{current_user: user}}) do
    sheet = Sheets.get_ingest_sheet!(sheet_id)

    case sheet.status do
      "awaiting_approval" ->
        if Roles.authorized?(user, :supermanager) do
          approve_ingest_sheet(sheet)
          {:ok, %{message: "approved"}}
        else
          {:error, message: "You must be a supermanager to approve AI ingest sheets"}
        end

      status when status in ["uploaded", "validating"] ->
        Sheets.claim_ingest_sheet_for_validation(sheet_id)
        |> start_if_not_validating(sheet_id)

      _ ->
        start_validation(sheet_id, fn -> validate_and_approve(sheet_id) end)
    end
  end

  def start_if_not_validating(:ok, sheet_id) do
    start_validation(sheet_id, fn -> run_claimed_validation(sheet_id) end)
  end

  def start_if_not_validating(:already_validating, _sheet_id) do
    {:ok, %{message: "validating"}}
  end

  defp start_validation(sheet_id, fun) do
    {response, pid} = Meadow.Async.run_once("validate:#{sheet_id}", fun)
    pid_string = pid |> :erlang.pid_to_list() |> List.to_string()
    {:ok, %{message: to_string(response) <> " : " <> pid_string}}
  end

  defp validate_and_approve(sheet_id) do
    sheet_id |> Validator.result()
    sheet_id |> Sheets.get_ingest_sheet!() |> approve_ingest_sheet()
  end

  # The run owns the sheet's "validating" status, so it must not end with the sheet
  # still in it. Validation runs in its own unlinked process so that even a crash
  # (which would kill a linked caller before any `after` block ran) comes back here
  # as a :DOWN message, and the sheet is returned to "uploaded" to be validated again.
  defp run_claimed_validation(sheet_id) do
    {:ok, pid} = Task.start(fn -> validate_and_approve(sheet_id) end)
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} ->
        if reason != :normal,
          do: Logger.error("Validation of ingest sheet #{sheet_id} crashed: #{inspect(reason)}")

        if Sheets.release_ingest_sheet_validation(sheet_id) > 0,
          do:
            Logger.warning(
              "Validation of ingest sheet #{sheet_id} ended without a final status; " <>
                "returned it to uploaded"
            )
    end
  end

  defp approve_ingest_sheet(%{status: "valid", ai_ingest: true} = ingest_sheet) do
    {:ok, sheet} = Sheets.update_ingest_sheet_status(ingest_sheet, "generating_preview")

    Meadow.Async.run_once("preview:#{sheet.id}", fn ->
      AIPreview.generate_and_store(sheet)
    end)
  end

  defp approve_ingest_sheet(%{status: status} = ingest_sheet)
       when status in ["valid", "awaiting_approval"] do
    case Sheets.update_ingest_sheet_status(ingest_sheet, "approved") do
      {:error, changeset} ->
        {
          :error,
          message: "Could not approve sheet", details: ChangesetErrors.humanize_errors(changeset)
        }

      {:ok, ingest_sheet} ->
        {response, pid} =
          Meadow.Async.run_once("ingest:#{ingest_sheet.id}", fn ->
            ingest_sheet
            |> SheetsToWorks.create_works_from_ingest_sheet()
          end)

        pid_string = pid |> :erlang.pid_to_list() |> List.to_string()
        {:ok, %{message: to_string(response) <> " : " <> pid_string}}
    end
  end

  defp approve_ingest_sheet(%{status: _}) do
    {
      :error,
      message: "Only valid ingest sheets can be approved"
    }
  end

  def create_ingest_sheet(_, args, %{context: %{current_user: user}}) do
    args =
      if Map.get(args, :ai_ingest, false) and not Roles.authorized?(user, :supermanager) do
        Map.put(args, :ai_ingest, false)
      else
        args
      end

    case Sheets.create_ingest_sheet(args) do
      {:error, changeset} ->
        {:error,
         message: "Could not create ingest sheet",
         details: ChangesetErrors.humanize_errors(changeset)}

      {:ok, ingest_sheet} ->
        {:ok, ingest_sheet}
    end
  end

  @invalid_delete_status ["validating", "approved", "completed", "error"]

  def delete_ingest_sheet(%{status: status}) when status in @invalid_delete_status do
    {
      :error,
      message: "Can't delete ingest sheet with status: " <> status
    }
  end

  def delete_ingest_sheet(%{status: _} = ingest_sheet) do
    case Sheets.delete_ingest_sheet(ingest_sheet) do
      {:error, changeset} ->
        {
          :error,
          message: "Could not delete ingest sheet",
          details: ChangesetErrors.humanize_errors(changeset)
        }

      {:ok, ingest_sheet} ->
        {:ok, ingest_sheet}
    end
  end

  def delete_ingest_sheet(_, args, _) do
    args[:sheet_id]
    |> Sheets.get_ingest_sheet!()
    |> delete_ingest_sheet()
  end

  def ingest_sheet_rows(_, args, _) do
    {
      :ok,
      args
      |> Rows.list_ingest_sheet_rows()
    }
  end

  def get_action_states(_, args, _) do
    {:ok,
     args[:object_id]
     |> ActionStates.get_states()
     |> Enum.map(&update_action_doc/1)}
  end

  def ingest_sheet_works(_, %{id: sheet_id, limit: limit}, _) do
    {:ok, sheet_id |> Sheets.list_ingest_sheet_works(limit)}
  end

  def ingest_sheet_works(_, %{id: sheet_id}, _) do
    {:ok, sheet_id |> Sheets.list_ingest_sheet_works()}
  end

  def ingest_sheet_work_count(_, %{id: sheet_id}, _) do
    {:ok, sheet_id |> Sheets.work_count()}
  end

  def ingest_sheet_counts(_, %{id: sheet_id}, _) do
    {:ok,
     %{
       total_works: sheet_id |> Sheets.work_count() || 0,
       total_file_sets: sheet_id |> Sheets.file_set_count() || 0,
       appended_file_sets: sheet_id |> Sheets.appended_file_set_count() || 0
     }
     |> Map.merge(Sheets.list_ingest_sheet_row_success_fail(sheet_id))}
  end

  def ingest_sheet_errors(_, %{id: sheet_id}, _) do
    {:ok, sheet_id |> Sheets.ingest_errors()}
  end

  defp update_action_doc(%ActionState{} = state) do
    with mod <- "Elixir.#{state.action}" |> String.to_atom() do
      if Code.ensure_loaded?(mod),
        do: %ActionState{state | action: mod.actiondoc()},
        else: state
    end
  end
end
