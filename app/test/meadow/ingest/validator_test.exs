defmodule Meadow.Ingest.ValidatorTest do
  use Meadow.DataCase
  use Meadow.S3Case

  alias Meadow.Config
  alias Meadow.Ingest.{Rows, Sheets, Validator}
  alias Meadow.Utils.AWS

  import WaitForIt

  @sheet_path "/validator_test/"
  @image_fixture "test/fixtures/coffee.tif"
  @json_fixture "test/fixtures/details.json"
  @video_fixture "test/fixtures/small.m4v"
  @vtt_fixture "test/fixtures/Donohue_002_01.vtt"
  @invalid_vtt_fixture "test/fixtures/invalid.vtt"
  @provenance_fixture "test/fixtures/provenance.json"

  setup context do
    project =
      project_fixture(%{
        id: "45289196-b5bc-44fd-bd99-dcf033f020f8"
      })

    sheet =
      ingest_sheet_fixture(%{
        title: to_string(context.test),
        project_id: project.id,
        filename: "s3://" <> @upload_bucket <> @sheet_path <> context.sheet
      })

    file_fixtures = [
      {@upload_bucket, @sheet_path <> context.sheet,
       File.read!("test/fixtures/#{context.sheet}")},
      {@ingest_bucket, "#{project.folder}/coffee.tif", File.read!(@image_fixture)},
      {@ingest_bucket, "#{project.folder}/details.json", File.read!(@json_fixture)},
      {@ingest_bucket, "#{project.folder}/small.m4v", File.read!(@video_fixture)},
      {@ingest_bucket, "#{project.folder}/Donohue_002_01.vtt", File.read!(@vtt_fixture)},
      {@ingest_bucket, "#{project.folder}/invalid.vtt", File.read!(@invalid_vtt_fixture)},
      {@ingest_bucket, "#{project.folder}/provenance.json", File.read!(@provenance_fixture)}
    ]

    file_fixtures
    |> Task.async_stream(
      fn {bucket, key, content} ->
        upload_object(bucket, key, content)

        AWS.check_object_tags!(bucket, key, Config.required_checksum_tags())
        |> wait(timeout: Config.checksum_wait_timeout(), frequency: 250)
      end,
      timeout: Config.checksum_wait_timeout()
    )
    |> Stream.run()

    on_exit(fn ->
      file_fixtures
      |> Task.async_stream(fn {bucket, key, _} -> delete_object(bucket, key) end)
      |> Stream.run()
    end)

    {:ok, %{sheet: sheet, project: project}}
  end

  describe "Ingest Sheet Validator" do
    @describetag :validator

    @tag sheet: "ingest_sheet.csv"
    test "validates an ingest sheet", context do
      assert(Validator.result(context.sheet.id) == "pass")
      ingest_sheet = Validator.validate(context.sheet.id)
      assert(ingest_sheet.file_errors == [])

      assert(ingest_sheet.status == "valid")
    end

    @tag sheet: "ingest_sheet_1000.csv"
    test "validates a large ingest sheet", context do
      assert(Validator.result(context.sheet.id))
      ingest_sheet = Validator.validate(context.sheet.id)
      assert(ingest_sheet.file_errors == [])

      assert(ingest_sheet.status == "valid")
    end

    @tag sheet: "ingest_sheet_wrong_headers.csv"
    test "fails an ingest sheet when the headers are wrong", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(
        ingest_sheet.file_errors == [
          "Required header missing: file_accession_number",
          "Invalid header: not_the_accession_number"
        ]
      )

      assert(ingest_sheet.status == "file_fail")
    end

    @tag sheet: "missing_ingest_sheet.csv"
    test "fails an ingest sheet the csv is missing", context do
      delete_object(@upload_bucket, @sheet_path <> "missing_ingest_sheet.csv")
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "file_fail")
    end

    @tag sheet: "ingest_sheet_missing_field.csv"
    test "fails an ingest sheet when a field is missing", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_missing_file.csv"
    test "fails an ingest sheet when a file is missing", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_incorrect_role.csv"
    test "fails when ingest sheet has invalid content for role", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_accession_exists.csv"
    test "fails when accession_number already exists", context do
      file_set_fixture(%{accession_number: "6777"})
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_accession_with_spaces.csv"
    test "fails when work or file accession_number isn't trimmed", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
      %{ingest_sheet_rows: rows} = Repo.preload(ingest_sheet, ingest_sheet_rows: :errors)

      assert Enum.filter(rows, fn row -> not Enum.empty?(row.errors) end)
             |> length() == 4
    end

    @tag sheet: "ingest_sheet_work_accession_exists.csv"
    test "fails when work_accession_number already exists", context do
      work_fixture(%{accession_number: "6779"})
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_duplicate_accession.csv"
    test "fails with duplicate accession_number", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id) |> Repo.preload(ingest_sheet_rows: :errors)

      assert(ingest_sheet.status == "row_fail")

      ingest_sheet
      |> Map.get(:ingest_sheet_rows)
      |> Enum.each(fn
        %{file_set_accession_number: "Donohue_001_02", errors: [error]} ->
          assert error.message ==
                   "file_accession_number: Donohue_001_02 is duplicated on rows 2, 3"

        %{file_set_accession_number: "Donohue_002_01", errors: [error]} ->
          assert error.message ==
                   "file_accession_number: Donohue_002_01 is duplicated on rows 5, 6, 7"

        row ->
          assert row.errors == []
      end)
    end

    @tag sheet: "ingest_sheet_missing_work_type.csv"
    test "fails with missing work type", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_invalid_work_image.csv"
    test "fails when specified work_image has an invalid role", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_missing_webvtt.csv"
    test "fails when the webvtt structure file is missing", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_invalid_webvtt.csv"
    test "fails when the webvtt structure file is invalid", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)

      assert(ingest_sheet.status == "row_fail")
    end

    @tag sheet: "ingest_sheet_provenance.csv"
    test "passes when a provenance file describes the files that name it", context do
      assert Validator.result(context.sheet.id) == "pass"
      ingest_sheet = Validator.validate(context.sheet.id)
      assert ingest_sheet.status == "valid"
    end

    @tag sheet: "ingest_sheet_invalid_provenance.csv"
    test "fails when a provenance file is missing, invalid, or about other files", context do
      assert Validator.result(context.sheet.id) == "fail"
      ingest_sheet = Validator.validate(context.sheet.id)
      assert ingest_sheet.status == "row_fail"

      errors =
        Map.new(1..4, fn row ->
          %{errors: errors} = Rows.get_row(ingest_sheet.id, row)
          {row, Enum.map(errors, &{&1.field, &1.message})}
        end)

      assert errors[1] ==
               [{"provenance", "provenance: Provenance file missing.json not found in the ingest bucket"}]

      assert errors[2] ==
               [{"provenance", "provenance: Provenance file invalid.vtt is not valid JSON"}]

      assert errors[3] ==
               [{"provenance", "provenance: Provenance file details.json does not describe any files"}]

      assert errors[4] ==
               [{"provenance", "provenance: provenance.json does not describe file Hinton_002_a"}]

      assert %{state: "pass", errors: []} = Rows.get_row(ingest_sheet.id, 5)
    end

    @tag sheet: "ingest_sheet_add_to_existing.csv"
    test "passes when work_accession_number exists and add_to_existing is true", context do
      work_fixture(%{accession_number: "Donohue_001"})
      assert Validator.result(context.sheet.id) == "pass"
      ingest_sheet = Validator.validate(context.sheet.id)
      assert ingest_sheet.status == "valid"
    end

    @tag sheet: "ingest_sheet_add_to_existing_missing_work.csv"
    test "fails when add_to_existing is true but work does not exist", context do
      assert Validator.result(context.sheet.id) == "fail"
      ingest_sheet = Validator.validate(context.sheet.id)
      assert ingest_sheet.status == "row_fail"
    end

    @tag sheet: "ingest_sheet_unsafe_filename.csv"
    test "fails when a filename contains characters that are not safe for S3 object keys",
         context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)
      assert(ingest_sheet.status == "row_fail")

      %{
        errors: [
          %Meadow.Ingest.Schemas.RowError{
            field: "filename",
            message: message
          }
        ]
      } = Rows.get_row(ingest_sheet.id, 2)

      assert String.contains?(message, "contains characters that are not safe for S3 object keys")
      assert String.contains?(message, " ")
    end

    @tag sheet: "ingest_sheet_non_ascii_filename.csv"
    test "reports a multi-byte character in a filename as one valid character", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Sheets.get_ingest_sheet!(context.sheet.id)
      assert(ingest_sheet.status == "row_fail")

      %{errors: [%Meadow.Ingest.Schemas.RowError{field: "filename", message: message}]} =
        Rows.get_row(ingest_sheet.id, 2)

      assert String.valid?(message)
      assert String.ends_with?(message, "not safe for S3 object keys: ö")
    end

    @tag sheet: "ingest_sheet_wrong_mime_type.csv"
    test "fails when the a file set has an invalid mime type", context do
      assert(Validator.result(context.sheet.id) == "fail")

      ingest_sheet = Validator.validate(context.sheet.id)
      assert(ingest_sheet.status == "row_fail")

      assert [%{count: 1, state: "fail"}, %{count: 8, state: "pass"}] =
               Sheets.list_ingest_sheet_row_counts(ingest_sheet.id)

      %{
        errors: [
          %Meadow.Ingest.Schemas.RowError{
            field: "filename",
            message: message
          }
        ]
      } = Rows.get_row(ingest_sheet.id, 9)

      assert String.contains?(message, [
               "Mime-type:",
               "not accepted for work type: AUDIO and file set role: A"
             ])
    end

    @tag sheet: "ingest_sheet_no_rows.csv"
    test "fails when the ingest sheet has no rows", context do
      assert Validator.result(context.sheet.id) == "fail"
      ingest_sheet = Validator.validate(context.sheet.id)
      assert ingest_sheet.status == "file_fail"
      assert ingest_sheet.file_errors == ["Ingest sheet has no rows"]
    end
  end

  describe "File set missing object tags" do
    @describetag :validator

    setup %{project: project} do
      wait(
        AWS.check_object_tags!(
          @ingest_bucket,
          "#{project.folder}/coffee.tif",
          Config.required_checksum_tags()
        ),
        timeout: Config.checksum_wait_timeout(),
        frequency: 250
      )

      S3.delete_object_tagging!(@ingest_bucket, "#{project.folder}/coffee.tif")

      :ok
    end

    @tag sheet: "ingest_sheet.csv"
    test "Will report validation error if file set missing object tags", context do
      assert(Validator.result(context.sheet.id) == "fail")
      ingest_sheet = Validator.validate(context.sheet.id)
      assert(ingest_sheet.status == "row_fail")

      assert [%{count: 5, state: "fail"}, %{count: 3, state: "pass"}] =
               Sheets.list_ingest_sheet_row_counts(ingest_sheet.id)

      %{
        errors: [
          %Meadow.Ingest.Schemas.RowError{
            field: "filename",
            message: message
          }
        ]
      } = Rows.get_row(ingest_sheet.id, 1)

      assert String.contains?(
               message,
               "filename: #{context.project.folder}/coffee.tif missing computed-md5 tag"
             )
    end
  end
end
