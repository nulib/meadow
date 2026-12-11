defmodule MeadowWeb.Schema.Mutation.ValidateIngestSheetTest do
  use Meadow.DataCase
  use MeadowWeb.ConnCase, async: false
  use Wormwood.GQLCase

  alias Meadow.Config
  alias Meadow.Ingest.Schemas.Sheet
  alias Meadow.Ingest.Sheets

  import ExUnit.CaptureLog

  load_gql(MeadowWeb.Schema, "test/gql/ValidateIngestSheet.gql")

  defp validate(sheet) do
    {:ok, result} = query_gql(variables: %{"sheetId" => sheet.id}, context: gql_context())
    get_in(result, [:data, "validateIngestSheet", "message"])
  end

  defp set_status(sheet, status, minutes_ago) do
    updated_at = DateTime.add(DateTime.utc_now(), -minutes_ago * 60, :second)

    from(s in Sheet, where: s.id == ^sheet.id)
    |> Repo.update_all(set: [status: status, updated_at: updated_at])
  end

  defp status(sheet), do: Sheets.get_ingest_sheet!(sheet.id).status

  # Points at a CSV that isn't in the upload bucket, so validation ends in file_fail
  defp missing_file_sheet do
    ingest_sheet_fixture(%{filename: "s3://#{Config.upload_bucket()}/missing/nothing.csv"})
  end

  test "doesn't start another run while a sheet is validating" do
    sheet = missing_file_sheet()
    set_status(sheet, "validating", 1)

    assert validate(sheet) == "validating"
    assert status(sheet) == "validating"
  end

  test "validates an uploaded sheet through to a final status" do
    sheet = missing_file_sheet()

    validate(sheet)
    assert status(sheet) == "file_fail"
  end

  test "takes over a sheet whose validation run went stale" do
    sheet = missing_file_sheet()
    set_status(sheet, "validating", 16)

    validate(sheet)
    assert status(sheet) == "file_fail"
  end

  test "returns the sheet to uploaded when the run crashes" do
    # A filename with no path makes the validator raise before it records anything
    sheet = ingest_sheet_fixture(%{filename: "not-a-uri.csv"})

    log = capture_log(fn -> validate(sheet) end)

    assert log =~ "Validation of ingest sheet #{sheet.id} crashed"
    assert status(sheet) == "uploaded"
  end
end
