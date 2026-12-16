defmodule Meadow.Pipeline.Actions.CreateC2paSidecarTest do
  use Meadow.S3Case
  use Meadow.DataCase
  use Meadow.PipelineCase

  alias Meadow.Data.{ActionStates, FileSets}

  alias Meadow.Pipeline.Actions.{
    CopyFileToPreservation,
    CreateC2paSidecar,
    GenerateFileSetDigests
  }

  alias Meadow.Utils.Pairtree

  import ExUnit.CaptureLog

  @premis "edu.northwestern.library.premis"
  @md5 "85062e8c916f55ae0c514cb0732cfb1f"
  @sha256 "412ca147684a67883226c644ee46b38460b787ec34e5b240983992af4812c0ac"
  @provenance_key "create_c2pa_sidecar_test/provenance.json"
  @provenance_file "s3://#{@ingest_bucket}/#{@provenance_key}"
  @provenance_fixture %{
    bucket: @ingest_bucket,
    key: @provenance_key,
    content: File.read!("test/fixtures/provenance.json")
  }

  # The real lambda signs the file; these tests are about what the action
  # sends it and what it does with the answer.
  setup do
    lambdas = Application.get_env(:meadow, :lambda)
    stub = {:local, {Path.expand("test/fixtures/lambda/c2pa_sidecar.js"), "handler"}}
    Application.put_env(:meadow, :lambda, Keyword.put(lambdas, :c2pa_sidecar, stub))
    on_exit(fn -> Application.put_env(:meadow, :lambda, lambdas) end)
  end

  setup tags do
    file_set =
      file_set_fixture(%{
        accession_number: Map.get(tags, :accession_number, "Hinton_001_a"),
        role: %{id: "A", scheme: "FILE_SET_ROLE"},
        core_metadata: %{
          digests: Map.get(tags, :digests, %{"sha256" => @sha256, "md5" => @md5}),
          label: Map.get(tags, :label, "page 1 verso"),
          location: "s3://#{@ingest_bucket}/create_c2pa_sidecar_test/Hinton_001_a.tif",
          mime_type: Map.get(tags, :mime_type, "image/tiff"),
          original_filename: "Hinton_001_a.tif"
        },
        derivatives:
          Map.get(tags, :derivatives, %{
            "provenance_file" => @provenance_file,
            "pyramid_tiff" => "s3://#{@pyramid_bucket}/pyramid.tif"
          })
      })

    # As CopyFileToPreservation leaves it
    id = file_set.id
    location = "s3://#{@preservation_bucket}/#{Pairtree.preservation_path(id)}"
    {:ok, file_set} = FileSets.update_file_set(file_set, %{core_metadata: %{location: location}})

    ActionStates.set_state!(file_set, GenerateFileSetDigests, "ok")
    ActionStates.set_state!(file_set, CopyFileToPreservation, "ok")

    received = Path.join(System.tmp_dir!(), "#{id}.c2pa.json")
    on_exit(fn -> File.rm(received) end)

    {:ok, file_set_id: id, location: location, sidecar: location <> ".c2pa", received: received}
  end

  describe "file set with a provenance file" do
    @describetag s3: [@provenance_fixture]

    test "creates a sidecar beside the preservation file", %{
      file_set_id: file_set_id,
      location: location,
      sidecar: sidecar,
      received: received
    } do
      assert {:ok, %{id: ^file_set_id}, %{}} =
               send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})

      assert ActionStates.ok?(file_set_id, CreateC2paSidecar)
      assert ActionStates.get_latest_state(file_set_id, CreateC2paSidecar).notes |> is_nil()

      file_set = FileSets.get_file_set!(file_set_id)
      assert FileSets.c2pa_sidecar?(file_set)

      assert FileSets.derivatives_map(file_set) == %{
               "c2pa_sidecar" => sidecar,
               "c2pa_json" => sidecar <> ".json",
               "pyramid_tiff" => "s3://#{@pyramid_bucket}/pyramid.tif"
             }

      event = received |> File.read!() |> Jason.decode!()

      assert %{
               "source" => ^location,
               "target" => ^sidecar,
               "mimeType" => "image/tiff",
               "title" => "page 1 verso",
               "digitalSourceType" => "http://cv.iptc.org/newscodes/digitalsourcetype/print"
             } = event

      assert [%{"action" => "c2pa.created"} | _] = event["actions"]
    end

    test "ends the file's history with what Meadow did", %{
      file_set_id: file_set_id,
      received: received
    } do
      send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})

      assert [ingestion, digest, replication] =
               received |> File.read!() |> Jason.decode!() |> Map.get("actions") |> Enum.take(-3)

      meadow = %{"name" => "Meadow", "version" => Meadow.Config.meadow_version()}

      assert ingestion["action"] == "#{@premis}.ingestion"
      assert ingestion["softwareAgent"] == meadow
      assert {:ok, _, _} = DateTime.from_iso8601(ingestion["when"])

      assert ingestion["parameters"][@premis]["fileSet"] == %{
               "id" => file_set_id,
               "accessionNumber" => "Hinton_001_a"
             }

      assert digest["action"] == "#{@premis}.messageDigestCalculation"
      assert digest["softwareAgent"] == meadow
      assert {:ok, _, _} = DateTime.from_iso8601(digest["when"])

      assert digest["parameters"][@premis]["fixity"] ==
               %{"messageDigestAlgorithm" => "SHA-256", "messageDigest" => @sha256}

      assert replication["action"] == "#{@premis}.replication"
      assert replication["description"] == "Copied to preservation storage"
      assert {:ok, _, _} = DateTime.from_iso8601(replication["when"])
    end

    @tag digests: %{"md5" => @md5}
    test "records the digest there is when there's no SHA-256", %{
      file_set_id: file_set_id,
      received: received
    } do
      send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})

      assert [_ingestion, digest, _replication] =
               received |> File.read!() |> Jason.decode!() |> Map.get("actions") |> Enum.take(-3)

      assert digest["action"] == "#{@premis}.messageDigestCalculation"

      assert digest["parameters"][@premis]["fixity"] ==
               %{"messageDigestAlgorithm" => "MD5", "messageDigest" => @md5}
    end

    @tag digests: %{}
    test "leaves the digest out of the history when none is recorded", %{
      file_set_id: file_set_id,
      received: received
    } do
      send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})

      actions =
        received
        |> File.read!()
        |> Jason.decode!()
        |> Map.get("actions")
        |> Enum.map(& &1["action"])

      assert Enum.take(actions, -2) == ["#{@premis}.ingestion", "#{@premis}.replication"]
      refute "#{@premis}.messageDigestCalculation" in actions
    end

    @tag label: "undescribed"
    test "keeps a sidecar that couldn't be described in JSON", %{
      file_set_id: file_set_id,
      sidecar: sidecar
    } do
      log =
        capture_log(fn ->
          assert {:ok, %{id: ^file_set_id}, %{}} =
                   send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})
        end)

      assert log =~ "Content credentials of file set #{file_set_id} not described"
      assert ActionStates.ok?(file_set_id, CreateC2paSidecar)

      assert ActionStates.get_latest_state(file_set_id, CreateC2paSidecar).notes ==
               "Content credentials created, but not described in JSON: Description failed"

      file_set = FileSets.get_file_set!(file_set_id)

      assert FileSets.derivatives_map(file_set) == %{
               "c2pa_sidecar" => sidecar,
               "pyramid_tiff" => "s3://#{@pyramid_bucket}/pyramid.tif"
             }
    end

    @tag label: "skip"
    test "carries on without a sidecar where signing isn't configured", %{
      file_set_id: file_set_id
    } do
      log =
        capture_log(fn ->
          assert {:ok, %{id: ^file_set_id}, %{}} =
                   send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})
        end)

      assert log =~ "No content credentials created for file set #{file_set_id}"
      assert_skipped(file_set_id, "No C2PA signing certificate is configured")
    end

    @tag label: "fail"
    test "carries on without a sidecar when signing fails", %{file_set_id: file_set_id} do
      capture_log(fn ->
        assert {:ok, %{id: ^file_set_id}, %{}} =
                 send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})
      end)

      assert_skipped(file_set_id, "Signing failed")
    end

    @tag accession_number: "Hinton_002_a"
    test "carries on without a sidecar for a file the provenance file doesn't describe", %{
      file_set_id: file_set_id
    } do
      capture_log(fn ->
        assert {:ok, %{id: ^file_set_id}, %{}} =
                 send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})
      end)

      assert_skipped(file_set_id, "Provenance file does not describe file Hinton_002_a")
    end

    @tag mime_type: "video/x-matroska"
    test "carries on without a sidecar for a file that isn't an image", %{
      file_set_id: file_set_id
    } do
      capture_log(fn ->
        assert {:ok, %{id: ^file_set_id}, %{}} =
                 send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})
      end)

      assert_skipped(file_set_id, "video/x-matroska files are not supported")
    end
  end

  describe "file set whose provenance file is gone" do
    test "carries on without a sidecar", %{file_set_id: file_set_id} do
      capture_log(fn ->
        assert {:ok, %{id: ^file_set_id}, %{}} =
                 send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})
      end)

      assert_skipped(file_set_id, "Provenance file #{@provenance_file} not found")
    end
  end

  describe "file set without a provenance file" do
    @describetag derivatives: %{"pyramid_tiff" => "s3://test-pyramids/pyramid.tif"}

    test "does nothing", %{file_set_id: file_set_id, received: received} do
      assert {:ok, %{id: ^file_set_id}, %{}} =
               send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{})

      assert ActionStates.ok?(file_set_id, CreateC2paSidecar)
      assert ActionStates.get_latest_state(file_set_id, CreateC2paSidecar).notes |> is_nil()

      file_set = FileSets.get_file_set!(file_set_id)
      refute FileSets.c2pa_sidecar?(file_set)

      assert FileSets.derivatives_map(file_set) ==
               %{"pyramid_tiff" => "s3://test-pyramids/pyramid.tif"}

      refute File.exists?(received)
    end
  end

  describe "replacement file" do
    @describetag s3: [@provenance_fixture]

    test "loses the content credentials of the file it replaces", %{
      file_set_id: file_set_id,
      sidecar: sidecar,
      received: received
    } do
      %{host: bucket, path: "/" <> key} = URI.parse(sidecar)
      upload_object(bucket, key, "the replaced file's sidecar")
      upload_object(bucket, key <> ".json", "{}")

      on_exit(fn ->
        delete_object(bucket, key)
        delete_object(bucket, key <> ".json")
      end)

      file_set = FileSets.get_file_set!(file_set_id)

      {:ok, _} =
        FileSets.update_file_set(file_set, %{
          derivatives:
            file_set
            |> FileSets.derivatives_map()
            |> Map.merge(%{"c2pa_sidecar" => sidecar, "c2pa_json" => sidecar <> ".json"})
        })

      log =
        capture_log(fn ->
          assert {:ok, %{id: ^file_set_id}, _} =
                   send_test_message(CreateC2paSidecar, %{file_set_id: file_set_id}, %{
                     context: "Version"
                   })
        end)

      assert log =~ "Removing the sidecar of the file replaced in file set #{file_set_id}"
      assert ActionStates.ok?(file_set_id, CreateC2paSidecar)
      refute object_exists?(bucket, key)
      refute object_exists?(bucket, key <> ".json")
      refute File.exists?(received)

      file_set = FileSets.get_file_set!(file_set_id)
      refute FileSets.c2pa_sidecar?(file_set)

      assert FileSets.derivatives_map(file_set) ==
               %{"pyramid_tiff" => "s3://#{@pyramid_bucket}/pyramid.tif"}
    end
  end

  defp assert_skipped(file_set_id, reason) do
    assert ActionStates.ok?(file_set_id, CreateC2paSidecar)

    assert ActionStates.get_latest_state(file_set_id, CreateC2paSidecar).notes ==
             "Content credentials not created: #{reason}"

    file_set = FileSets.get_file_set!(file_set_id)
    refute FileSets.c2pa_sidecar?(file_set)
    assert FileSets.derivative(file_set, "provenance_file") == @provenance_file
  end
end
